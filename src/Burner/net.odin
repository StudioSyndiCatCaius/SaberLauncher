package burner

import "core:fmt"
import "core:os"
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

HTTP_QUERY_CONTENT_LENGTH :: 5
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

// An open request; http_close when done.
Http_Req :: struct {
	net, conn, req: HINTERNET,
	status:         int,
	length:         i64, // of the answer, 0 = not said
}

http_close :: proc(r: ^Http_Req) {
	for h in ([]HINTERNET{r.req, r.conn, r.net}) do if h != nil do InternetCloseHandle(h)
	r^ = {}
}

// headers: "Name: value\r\n..." lines. body may be nil.
http_open :: proc(method, url: string, headers := "", body: []u8 = nil) -> (r: Http_Req, err: string) {
	if !load_wininet() do return {}, "wininet.dll unavailable"
	u, ok := parse_url(url)
	if !ok do return {}, fmt.tprintf("Bad URL: %s", url)
	defer if err != "" do http_close(&r)
	r.net = InternetOpenW(win.L("SaberBurner/3.0"), 0, nil, nil, 0)
	if r.net == nil do return r, "Could not start an internet session"
	r.conn = InternetConnectW(r.net, win.utf8_to_wstring(u.host), u.port, nil, nil, INTERNET_SERVICE_HTTP, 0, 0)
	if r.conn == nil do return r, fmt.tprintf("Could not connect to %s", u.host)
	flags: u32 = INTERNET_FLAG_RELOAD | INTERNET_FLAG_NO_CACHE_WRITE | INTERNET_FLAG_NO_UI | INTERNET_FLAG_NO_COOKIES
	if u.secure do flags |= INTERNET_FLAG_SECURE
	r.req = HttpOpenRequestW(r.conn, win.utf8_to_wstring(method), win.utf8_to_wstring(u.path), nil, nil, nil, flags, 0)
	if r.req == nil do return r, "Could not open the request"
	hdr := headers
	if hdr != "" && !strings.has_suffix(hdr, "\r\n") do hdr = fmt.tprintf("%s\r\n", hdr)
	hw := hdr != "" ? win.utf8_to_wstring(hdr) : nil
	if !HttpSendRequestW(r.req, hw, hdr != "" ? 0xFFFFFFFF : 0, len(body) > 0 ? raw_data(body) : nil, u32(len(body))) {
		return r, fmt.tprintf("Request to %s failed (error %d)", u.host, win.GetLastError())
	}
	code: u32
	sz := u32(size_of(code))
	HttpQueryInfoW(r.req, HTTP_QUERY_STATUS_CODE | HTTP_QUERY_FLAG_NUMBER, &code, &sz, nil)
	r.status = int(code)
	text: [32]u16
	sz = size_of(text)
	if HttpQueryInfoW(r.req, HTTP_QUERY_CONTENT_LENGTH, &text[0], &sz, nil) do r.length, _ = strconv.parse_i64(w2s(text[:]))
	return r, ""
}

// The whole answer in memory. data is heap (caller deletes).
http_request :: proc(method, url: string, headers := "", body: []u8 = nil) -> (status: int, data: []u8, err: string) {
	r, e := http_open(method, url, headers, body)
	if e != "" do return 0, nil, e
	defer http_close(&r)
	out: [dynamic]u8
	buf: [64 * 1024]u8
	for {
		got: u32
		if !InternetReadFile(r.req, &buf[0], len(buf), &got) {
			delete(out)
			return r.status, nil, "Connection interrupted"
		}
		if got == 0 do break
		append(&out, ..buf[:got])
	}
	return r.status, out[:], ""
}

// Called with the bytes on disk so far and how many there will be (0 = unknown); return false to stop.
Download_Tick :: #type proc(done, total: i64) -> bool

// Streams url into path through "<path>.part", continuing a .part left by an earlier try.
// size = the expected size (0 = unknown). "" = OK.
http_download :: proc(url, path: string, headers := "", size: i64 = 0, tick: Download_Tick = nil) -> string {
	size := size
	part := fmt.tprintf("%s.part", path)
	have := max(file_size(part), 0)
	if size > 0 && have > size {
		os.remove(part)
		have = 0
	}
	if size == 0 || have < size {
		hdr := headers
		if have > 0 do hdr = fmt.tprintf("%sRange: bytes=%d-\r\n", hdr, have)
		r, e := http_open("GET", url, hdr)
		if e != "" do return e
		defer http_close(&r)
		if r.status >= 400 do return fmt.tprintf("HTTP %d", r.status)
		if r.status != 206 do have = 0 // the server sends it from the start
		if size == 0 && r.length > 0 do size = have + r.length
		f, ferr := os.open(part, have > 0 ? {.Write, .Append} : {.Write, .Create, .Trunc})
		if ferr != nil do return fmt.tprintf("Could not write %s", part)
		defer os.close(f)
		buf := make([]u8, 256 * 1024)
		defer delete(buf)
		for {
			got: u32
			if !InternetReadFile(r.req, raw_data(buf), u32(len(buf)), &got) do return "Connection interrupted"
			if got == 0 do break
			n, werr := os.write(f, buf[:got])
			if werr != nil || n != int(got) do return "Could not write the download (is the disk full?)"
			have += i64(got)
			if tick != nil && !tick(have, size) do return CANCELLED
		}
	}
	if size > 0 && have != size do return fmt.tprintf("Incomplete download (%d of %d bytes)", have, size)
	os.remove(path)
	if os.rename(part, path) != nil do return fmt.tprintf("Could not write %s", path)
	return ""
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
