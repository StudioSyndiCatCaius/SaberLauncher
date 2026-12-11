#+build ignore
package platforms

// Android implementation of the platform contract (platforms.odin). Not written yet.
// Odin has no `android` build tag: Android builds are linux with -subtarget:android, so this file
// is ignored for now. When it's written, drop the tag above and put its procs under
// `when ODIN_PLATFORM_SUBTARGET == .Android` (with linux.odin's under the opposite condition).
