package burner

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"

// How big game folders and ROMs are, measured on a worker thread the first time someone asks.

Size_Job :: struct {
	key:   string,
	paths: []string,
	bytes: i64,
}

MEASURING :: i64(-1)

sizes: map[string]i64 // main thread; MEASURING while it's on its way
sizes_gen: int
sizes_mu: sync.Mutex
sizes_sema: sync.Sema
sizes_queue: [dynamic]^Size_Job
sizes_done: [dynamic]^Size_Job
sizes_started: bool

// Bytes of these files / folders together, MEASURING until known. key: what the answer is kept under.
size_of_paths :: proc(key: string, paths: []string) -> i64 {
	if len(paths) == 0 do return 0
	if b, ok := sizes[key]; ok do return b
	j := new(Size_Job)
	j.key = strings.clone(key)
	j.paths = make([]string, len(paths))
	for p, i in paths do j.paths[i] = strings.clone(p)
	sizes[strings.clone(key)] = MEASURING
	if !sizes_started {
		sizes_started = true
		thread.create_and_start(sizes_worker, self_cleanup = true)
	}
	{
		sync.guard(&sizes_mu)
		append(&sizes_queue, j)
	}
	sync.sema_post(&sizes_sema)
	return MEASURING
}

sizes_worker :: proc() {
	context = runtime.default_context()
	for {
		sync.sema_wait(&sizes_sema)
		j: ^Size_Job
		{
			sync.guard(&sizes_mu)
			if len(sizes_queue) > 0 do j = pop_front(&sizes_queue)
		}
		if j == nil do continue
		for p in j.paths do j.bytes += path_bytes(p)
		free_all(context.temp_allocator)
		sync.guard(&sizes_mu)
		append(&sizes_done, j)
	}
}

// A folder with everything in it, or a file with the tracks it brings along.
path_bytes :: proc(p: string) -> i64 {
	if !os.is_dir(p) {
		n := max(file_size(p), 0)
		for c in disc_companions(p) do n += max(file_size(c), 0)
		return n
	}
	total: i64
	walk_dir(p, proc(path: string, is_dir: bool, user: rawptr) -> bool {
		if !is_dir do (^i64)(user)^ += max(file_size(path), 0)
		return true
	}, &total)
	return total
}

// Main thread, every frame.
poll_sizes :: proc() {
	sync.guard(&sizes_mu)
	for j in sizes_done {
		if j.key in sizes do sizes[j.key] = j.bytes
		sizes_gen += 1
		delete(j.key)
		for p in j.paths do delete(p)
		delete(j.paths)
		free(j)
	}
	clear(&sizes_done)
}

fmt_bytes :: proc(b: i64) -> string {
	return b == MEASURING ? "Measuring…" : fmt_size(u64(max(b, 0)))
}
