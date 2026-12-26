/*
** Saber: UTF-8 file paths on Windows.
** The CRT's fopen / remove / rename take ANSI-codepage paths, so a Lua script couldn't open
** "STAR WARS™ ..." (Saber hands Lua UTF-8 everywhere). luaconf.h routes Lua's calls here: the
** path is converted from UTF-8 to UTF-16 and the wide CRT call is used. Not Saber-specific.
*/
#if defined(_WIN32)

#include <stdio.h>
#include <stdlib.h>
#include <windows.h>

static wchar_t *l_widen (const char *s) {
  int n;
  wchar_t *w;
  if (s == NULL) return NULL;
  n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
  if (n <= 0) return NULL;  /* not UTF-8: caller falls back to the ANSI call */
  w = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)n);
  if (w != NULL) MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n);
  return w;
}

FILE *lutf8_fopen (const char *path, const char *mode) {
  wchar_t *wp = l_widen(path), *wm = l_widen(mode);
  FILE *f;
  if (wp == NULL || wm == NULL) f = fopen(path, mode);
  else f = _wfopen(wp, wm);
  free(wp); free(wm);
  return f;
}

FILE *lutf8_freopen (const char *path, const char *mode, FILE *stream) {
  wchar_t *wp = l_widen(path), *wm = l_widen(mode);
  FILE *f;
  if (wp == NULL || wm == NULL) f = freopen(path, mode, stream);
  else f = _wfreopen(wp, wm, stream);
  free(wp); free(wm);
  return f;
}

int lutf8_remove (const char *path) {
  wchar_t *wp = l_widen(path);
  int r = (wp == NULL) ? remove(path) : _wremove(wp);
  free(wp);
  return r;
}

int lutf8_rename (const char *from, const char *to) {
  wchar_t *wf = l_widen(from), *wt = l_widen(to);
  int r;
  if (wf == NULL || wt == NULL) r = rename(from, to);
  else r = _wrename(wf, wt);
  free(wf); free(wt);
  return r;
}

#else
typedef int lutf8path_unused;  /* ISO C: no empty translation unit */
#endif
