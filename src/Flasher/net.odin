package flasher

import "core:fmt"
import "core:strconv"
import "core:strings"
import win "core:sys/windows"

// HTTP(S) over WinINet (loaded at runtime). Blocking; call from worker threads.

HINTERNET :: rawptr
InternetOpenW: proc "system" (agent: win.LPCWSTR, access: u32, proxy, bypass: win.LPCWSTR, flags: u32) -> HINTERNET
InternetConnectW: proc "system" (h: HINTERNET, host: win.LPCWSTR, port: u16, user, pass: win.LPCWSTR, service: u32, flags: u32, ctx: uintptr) -> HINTERNET
HttpOpenRequestW: proc "system" (h: HINTERNET, verb, object, version, referrer: win.LPCWSTR, accept: ^win.LPCWSTR, flags: u32, ctx: uintptr) -> HINTERNET
HttpSendRequestW: proc "system" (h: HINTERNET, headers: win.LPCWSTR, headers_len: u32, optional: rawptr, optional_len: u32) -> win.BOOL
InternetReadFile: proc "system" (h: HINTERNET, buf: rawptr, to_read: u32, read: ^u32) -> win.BOOL
InternetCloseHandle: proc "system" (h: HINTERNET) -> win.BOOL
HttpQueryInfoW: proc "system" (h: HINTERNET, level: u32, buf: rawptr, len: ^u32, index: ^u32) -> win.BOOL

HTTP_QUERY_STATUS_CODE :: 19
HTTP_QUERY_FLAG_NUMBER :: 0x20000000
INTERNET_SERVICE_HTTP :: 3
INTERNET_FLAG_SECURE :: 0x00800000
INTERNET_FLAG_RELOAD :: 0x80000000
INTERNET_FLAG_NO_CACHE_WRITE :: 0x04000000
INTERNET_FLAG_NO_UI :: 0x00000200
INTERNET_FLAG_NO_COOKIES :: 0x00080000

load_wininet :: proc() -> bool {
	if InternetOpenW != nil do return true
	m := win.LoadLibraryW(win.L("wininet.dll"))
	if m == nil do return false
	InternetConnectW = auto_cast win.GetProcAddress(m, "InternetConnectW")
	HttpOpenRequestW = auto_cast win.GetProcAddress(m, "HttpOpenRequestW")
	HttpSendRequestW = auto_cast win.GetProcAddress(m, "HttpSendRequestW")
	InternetReadFile = auto_cast win.GetProcAddress(m, "InternetReadFile")
	InternetCloseHandle = auto_cast win.GetProcAddress(m, "InternetCloseHandle")
	HttpQueryInfoW = auto_cast win.GetProcAddress(m, "HttpQueryInfoW")
	InternetOpenW = auto_cast win.GetProcAddress(m, "InternetOpenW")
	return InternetOpenW != nil
}

Url_Parts :: struct {
	secure: bool,
	host:   string,
	port:   u16,
	path:   string, // with query
}

parse_url :: proc(url: string) -> (u: Url_Parts, ok: bool) {
	rest := url
	switch {
	case strings.has_prefix(rest, "https://"):
		u.secure, u.port = true, 443
		rest = rest[8:]
	case strings.has_prefix(rest, "http://"):
		u.port = 80
		rest = rest[7:]
	case strings.has_prefix(rest, "//"):
		u.secure, u.port = true, 443
		rest = rest[2:]
	case:
		return {}, false
	}
	slash := strings.index_any(rest, "/?")
	host := slash < 0 ? rest : rest[:slash]
	u.path = slash < 0 ? "/" : rest[slash:]
	if u.path[0] == '?' do u.path = fmt.tprintf("/%s", u.path)
	if c := strings.last_index_byte(host, ':'); c >= 0 {
		if p, pok := strconv.parse_int(host[c + 1:]); pok do u.port = u16(p)
		host = host[:c]
	}
	u.host = host
	return u, host != ""
}

// headers: "Name: value\r\n..." lines. body may be nil. data is heap (caller deletes).
http_request :: proc(method, url: string, headers := "", body: []u8 = nil) -> (status: int, data: []u8, err: string) {
	if !load_wininet() do return 0, nil, "wininet.dll unavailable"
	u, ok := parse_url(url)
	if !ok do return 0, nil, fmt.tprintf("Bad URL: %s", url)
	hnet := InternetOpenW(win.L("SaberFlasher/2.0"), 0, nil, nil, 0)
	if hnet == nil do return 0, nil, "Could not start an internet session"
	defer InternetCloseHandle(hnet)
	hconn := InternetConnectW(hnet, win.utf8_to_wstring(u.host), u.port, nil, nil, INTERNET_SERVICE_HTTP, 0, 0)
	if hconn == nil do return 0, nil, fmt.tprintf("Could not connect to %s", u.host)
	defer InternetCloseHandle(hconn)
	flags: u32 = INTERNET_FLAG_RELOAD | INTERNET_FLAG_NO_CACHE_WRITE | INTERNET_FLAG_NO_UI | INTERNET_FLAG_NO_COOKIES
	if u.secure do flags |= INTERNET_FLAG_SECURE
	hreq := HttpOpenRequestW(hconn, win.utf8_to_wstring(method), win.utf8_to_wstring(u.path), nil, nil, nil, flags, 0)
	if hreq == nil do return 0, nil, "Could not open the request"
	defer InternetCloseHandle(hreq)
	hdr := headers
	if hdr != "" && !strings.has_suffix(hdr, "\r\n") do hdr = fmt.tprintf("%s\r\n", hdr)
	hw := hdr != "" ? win.utf8_to_wstring(hdr) : nil
	if !HttpSendRequestW(hreq, hw, hdr != "" ? 0xFFFFFFFF : 0, len(body) > 0 ? raw_data(body) : nil, u32(len(body))) {
		return 0, nil, fmt.tprintf("Request to %s failed (error %d)", u.host, win.GetLastError())
	}
	code: u32
	sz := u32(size_of(code))
	HttpQueryInfoW(hreq, HTTP_QUERY_STATUS_CODE | HTTP_QUERY_FLAG_NUMBER, &code, &sz, nil)
	out: [dynamic]u8
	buf: [64 * 1024]u8
	for {
		got: u32
		if !InternetReadFile(hreq, &buf[0], len(buf), &got) {
			delete(out)
			return int(code), nil, "Connection interrupted"
		}
		if got == 0 do break
		append(&out, ..buf[:got])
	}
	return int(code), out[:], ""
}

http_get :: proc(url: string, headers := "") -> (status: int, data: []u8, err: string) {
	return http_request("GET", url, headers)
}

url_encode :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for b in transmute([]u8)s {
		switch b {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '_', '.', '~':
			strings.write_byte(&sb, b)
		case:
			fmt.sbprintf(&sb, "%%%02X", b)
		}
	}
	return strings.to_string(sb)
}

// Picture type from its first bytes ("" = not a picture, e.g. an error page).
sniff_image_ext :: proc(b: []u8) -> string {
	if len(b) < 12 do return ""
	switch {
	case b[0] == 0x89 && b[1] == 'P' && b[2] == 'N' && b[3] == 'G': return ".png"
	case b[0] == 0xFF && b[1] == 0xD8: return ".jpg"
	case b[0] == 'G' && b[1] == 'I' && b[2] == 'F': return ".gif"
	case b[0] == 'B' && b[1] == 'M': return ".bmp"
	case string(b[0:4]) == "RIFF" && string(b[8:12]) == "WEBP": return ".webp"
	case b[0] == 0 && b[1] == 0 && b[2] == 1 && b[3] == 0: return ".ico"
	}
	return ""
}

// Downloads a picture to <base><ext> (ext sniffed). Returns the file path (temp string).
download_image :: proc(url, base: string) -> (path: string, err: string) {
	status, data, e := http_get(url)
	defer delete(data)
	if e != "" do return "", e
	if status >= 400 do return "", fmt.tprintf("HTTP %d", status)
	ext := sniff_image_ext(data)
	if ext == "" do return "", "not a picture"
	path = fmt.tprintf("%s%s", base, ext)
	if !write_file(path, data) do return "", fmt.tprintf("could not write %s", path)
	return path, ""
}
