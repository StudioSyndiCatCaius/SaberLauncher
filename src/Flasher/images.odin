package flasher

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import plat "../saber/platforms"
import rl "vendor:raylib"

// Texture cache keyed by local path or URL. URLs download on worker threads into
// APP\flasher\cache\img\; files are decoded on the main thread (a few per frame) and
// textures nobody drew for a while are unloaded.

THUMB_PX :: 360
IMG_WORKERS :: 3

Img_State :: enum {
	Pending,  // URL waiting for a worker
	Fetching,
	Ready,    // file on disk, not decoded yet
	Loaded,
	Failed,
}

Img :: struct {
	key:       string,
	file:      string,
	state:     Img_State,
	tex:       rl.Texture2D,
	last_used: f64,
}

images: map[string]^Img
img_mu: sync.Mutex
img_queue: [dynamic]^Img
img_threads: [IMG_WORKERS]^thread.Thread
img_quit: bool

is_url :: proc(s: string) -> bool {
	return strings.has_prefix(s, "http://") || strings.has_prefix(s, "https://") || strings.has_prefix(s, "//")
}

img_cache_base :: proc(url: string) -> string {
	return data_path("cache", "img", fmt.tprintf("%016x", str_id(url)))
}

// Cached download of url, if any (temp string).
img_cached_file :: proc(url: string) -> string {
	base := img_cache_base(url)
	for ext in ([]string{".png", ".jpg", ".webp", ".gif", ".bmp", ".ico"}) {
		p := fmt.tprintf("%s%s", base, ext)
		if os.exists(p) do return p
	}
	return ""
}

image_tex :: proc(key: string) -> (rl.Texture2D, bool) {
	if key == "" do return {}, false
	img, found := images[key]
	if !found {
		img = new(Img)
		img.key = strings.clone(key)
		if is_url(key) {
			if f := img_cached_file(key); f != "" {
				img.file = strings.clone(f)
				img.state = .Ready
			} else {
				img.state = .Pending
				sync.guard(&img_mu)
				append(&img_queue, img)
			}
		} else if os.exists(key) {
			img.file = strings.clone(key)
			img.state = .Ready
		} else {
			img.state = .Failed
		}
		images[img.key] = img
	}
	img.last_used = rl.GetTime()
	return img.tex, sync.atomic_load(&img.state) == .Loaded
}

// Drops a key so the next draw reloads it (file replaced on disk).
image_forget :: proc(key: string) {
	img, found := images[key]
	if !found do return
	if sync.atomic_load(&img.state) == .Pending || sync.atomic_load(&img.state) == .Fetching do return // a worker holds it
	if img.tex.id != 0 do rl.UnloadTexture(img.tex)
	delete_key(&images, key)
	delete(img.key)
	delete(img.file)
	free(img)
}

images_start :: proc() {
	make_dirs(data_path("cache", "img"))
	for &t in img_threads {
		t = thread.create(img_worker)
		thread.start(t)
	}
}

img_worker :: proc(t: ^thread.Thread) {
	for !sync.atomic_load(&img_quit) {
		img: ^Img
		{
			sync.guard(&img_mu)
			if len(img_queue) > 0 {
				// newest first: what's on screen now
				img = pop(&img_queue)
				img.state = .Fetching
			}
		}
		if img == nil {
			time.sleep(40 * time.Millisecond)
			continue
		}
		url := img.key
		if strings.has_prefix(url, "//") do url = fmt.tprintf("https:%s", url)
		path, err := download_image(url, img_cache_base(img.key))
		sync.guard(&img_mu)
		if err == "" {
			img.file = strings.clone(path)
			sync.atomic_store(&img.state, Img_State.Ready)
		} else {
			sync.atomic_store(&img.state, Img_State.Failed)
		}
		free_all(context.temp_allocator)
	}
}

// Main thread, once per frame.
images_pump :: proc() {
	now := rl.GetTime()
	decoded := 0
	loaded := 0
	for _, img in images {
		st := sync.atomic_load(&img.state)
		if st == .Loaded {
			loaded += 1
			// unload what's been off screen for a while
			if now - img.last_used > 20 {
				rl.UnloadTexture(img.tex)
				img.tex = {}
				img.state = .Ready
			}
			continue
		}
		if st != .Ready || decoded >= 3 || now - img.last_used > 1 do continue
		decoded += 1
		pic, ok := load_image(img.file, THUMB_PX)
		if !ok {
			img.state = .Failed
			continue
		}
		img.tex = rl.LoadTextureFromImage(pic)
		rl.UnloadImage(pic)
		if img.tex.id == 0 {
			img.state = .Failed
			continue
		}
		rl.GenTextureMipmaps(&img.tex)
		rl.SetTextureFilter(img.tex, .TRILINEAR)
		img.state = .Loaded
	}
}

// Any picture file -> RGBA image no bigger than max_px (0 = full size).
// This raylib build has no JPG/WebP decoder, so those go through the Windows shell.
load_image :: proc(path: string, max_px: i32 = 0) -> (rl.Image, bool) {
	if path == "" || !os.exists(path) do return {}, false
	img: rl.Image
	switch ext_lower(path) {
	case ".png", ".bmp", ".tga", ".gif", ".qoi":
		img = rl.LoadImage(cs(path))
	case ".ico":
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err == nil do img, _ = ico_decode(data)
	}
	if img.data == nil {
		sz := max_px > 0 ? max_px : 2048
		ok: bool
		img, ok = plat.shell_image(path, sz, sz, still = true)
		if !ok do return {}, false
	}
	rl.ImageFormat(&img, .UNCOMPRESSED_R8G8B8A8)
	if max_px > 0 && (img.width > max_px || img.height > max_px) {
		s := f32(max_px) / f32(max(img.width, img.height))
		rl.ImageResize(&img, max(1, i32(f32(img.width) * s)), max(1, i32(f32(img.height) * s)))
	}
	return img, true
}
