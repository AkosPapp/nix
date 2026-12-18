/*
 * scratch-artifacts: keep build-artifact directories OUT of the working tree's
 * snapshot/replication path by parking their contents in a mirror tree on the
 * scratch dataset and leaving a symlink behind. One binary, two modes:
 *
 *   watch  fanotify hook: redirect an artifact directory the moment it appears
 *          under a watch root.
 *   sweep  reconciliation pass: do the same for everything that already exists
 *          (first enable, directories created while the machine slept, while
 *          the daemon was down, or after a fanotify queue overflow, and
 *          everything the watcher had to defer because it lost the race
 *          against a compiler).
 *
 * ---------------------------------------------------------------------------
 * What the "create-time hook" honestly is (read before trusting it)
 * ---------------------------------------------------------------------------
 * FAN_CREATE is an INFORMATIONAL fanotify event (FAN_CLASS_NOTIF). It fires
 * AFTER mkdir(2) has already created the directory on the watched filesystem;
 * it cannot veto or redirect the syscall. Nor is a per-directory mark
 * available: FAN_CREATE requires FAN_MARK_FILESYSTEM, so the mark covers the
 * whole filesystem and every create on it is delivered and filtered here in
 * userspace. The filter is a basename strcmp plus a cached verdict before any
 * fork or path work, and once the artifact trees live on the *scratch*
 * filesystem they are not marked at all - steady-state traffic is ordinary
 * source-tree churn that no name matches.
 *
 * The hook therefore is: create -> event -> move the (empty) directory into
 * the mirror and swap a symlink into its place. The move is ONE
 * renameat2(RENAME_EXCHANGE) with a temporary symlink: atomic, and the path
 * is never even momentarily absent (the naive rmdir+symlink sequence
 * reproduced a builder-visible ENOENT under a 300-mkdir burst - fixed by the
 * exchange, verified live on tmpfs and ZFS on 6.18.67). The creator never
 * notices: every later path lookup of <dir>/... resolves through the symlink
 * into the mirror. Races, and their ceilings, honestly:
 *
 *   creator wrote into the dir between our emptiness check and the swap ->
 *   caught by the swap's own re-check: young content is swapped straight back
 *   (same inodes, open fds never noticed) and the dir is deferred; idle
 *   content is carried into the mirror.
 *   creator raced into the pre-exchange check window and the dir went quiet
 *   inside minIdleSeconds -> it is carried to the mirror on the next sweep,
 *   merged if a half-done redirect left content there.
 *   FAN_CREATE never fires for content written into a PRE-EXISTING directory,
 *   and no watcher can undo an fd already open on the original directory -
 *   an informational event has no veto. This is the hard ceiling, and why the
 *   sweeper is part of the mechanism rather than a nicety: it reconciles
 *   whatever the events could not see, and it is what moves the directories
 *   that existed before the service was ever enabled.
 *
 * ---------------------------------------------------------------------------
 * Which directories count as artifacts (the gate)
 * ---------------------------------------------------------------------------
 * Candidate = a real DIRECTORY (symlinks are never followed) whose basename is
 * not in the exclude list (".git", "result": never a work tree, never a nix
 * result symlink) and whose path is not inside the mirror. Then:
 *
 *   inside a git work tree -> eligible IFF `git check-ignore <dir>/` reports
 *                            the directory ignored. This is the "gitignores
 *                            append to the list" rule: a repo that ignores
 *                            `.next/` or `my-custom-build/` gets those
 *                            redirected although the names appear nowhere in
 *                            our config, while a TRACKED directory named
 *                            `target` or `.cargo` (a committed
 *                            .cargo/config.toml) is never touched, because
 *                            check-ignore does not report a path that carries
 *                            tracked content. --strict-names additionally
 *                            requires the name list to match.
 *   outside any repo       -> only the fallback list (--outside): no repo
 *                            governance, no permission slip, so ambiguous
 *                            words (build/dist/out) and configuration
 *                            directories (.cargo) are never moved.
 *
 * check-ignore is asked in BATCHES - one `git -c safe.directory=* -C <top>
 * check-ignore -z --stdin` per work tree per burst (watch) or per 512
 * candidates (sweep), never per event - and verdicts sit in a TTL cache, so a
 * mkdir burst costs no extra forks and a .gitignore edit goes stale within
 * cacheTtl seconds. safe.directory=* is passed because the daemon runs as root
 * over another user's repositories: without it git refuses a "dubious
 * ownership" tree and every verdict would silently degrade to "not ignored".
 * A batch whose git call fails outright is reported UNKNOWN, and unknown is
 * never eligible: the daemon moves nothing it cannot prove ignored.
 *
 * We never descend INTO a candidate directory, never into .git, never across a
 * mount boundary, and never into a candidate that directly contains .git (a
 * nested repo or submodule checkout is a work tree, not build output).
 *
 * ---------------------------------------------------------------------------
 * The mirror
 * ---------------------------------------------------------------------------
 * <scratch>/<canonical absolute path>:
 *   /home/akos/Projects/x/target -> /scratch/artifacts/home/akos/Projects/x/target
 * A plain path mirror: injective by construction, self-describing under `ls`,
 * and `rm -rf /scratch/artifacts/<project>` is a valid cleanup verb (the whole
 * point - the alternative is `cargo clean` across forty repositories). Paths
 * are realpath()ed so watcher and sweeper agree on one spelling and cannot
 * grow twin mirrors; both resolve through the same encoding. Mirror parents
 * and leaves are chowned to the source directory's owner, so root doing the
 * moving never leaves a user unable to write into their own build tree.
 *
 * Safety valves: minIdleSeconds (a directory being written to is not moved
 * under a running build's feet), --dry-run, and self-heal of a dangling
 * redirect symlink (deleting a mirror is a supported cleanup; the symlink
 * that outlived it gets its target re-created).
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/fanotify.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* UAPI values this file needs that older glibc/kernel headers may not carry
 * (fetched 2026-12-17 from linux/fanotify.h; guard so newer headers win). */
#ifndef FAN_REPORT_CLOEXEC
#define FAN_REPORT_CLOEXEC 0x00000020
#endif
#ifndef FAN_REPORT_NAME_FID
#define FAN_REPORT_NAME_FID 0x00000800
#endif
#ifndef FAN_EVENT_INFO_TYPE_NEW_DFID_NAME
#define FAN_EVENT_INFO_TYPE_NEW_DFID_NAME 12
#endif
#ifndef RENAME_EXCHANGE
#define RENAME_EXCHANGE 2 /* linux/renameat2.h; glibc's stdio.h carries it too */
#endif

/* Tool paths baked in at build time (-DPROG_*): the units run with no PATH,
 * so nothing can steer these through the environment. Bare names remain for
 * hand-testing in a shell. */
#ifndef PROG_CP
#define PROG_CP "cp"
#endif
#ifndef PROG_RM
#define PROG_RM "rm"
#endif
#ifndef PROG_GIT
#define PROG_GIT "git"
#endif

#define MAX_ROOTS 64
#define BATCH 512

/* ------------------------------------------------------------------ namesets */

struct nameset {
  const char **v;
  size_t n, cap;
};

static void *xmalloc(size_t);
static void *xrealloc(void *, size_t);
static char *xstrdup(const char *);
static char *xasprintf(const char *, ...);

static void ns_add(struct nameset *s, const char *name) {
  if (s->n == s->cap) {
    s->cap = s->cap ? s->cap * 2 : 16;
    s->v = xrealloc(s->v, s->cap * sizeof *s->v);
  }
  s->v[s->n++] = name;
}

static void ns_from_array(struct nameset *s, const char **v) {
  for (size_t i = 0; v[i]; i++)
    ns_add(s, v[i]);
}

static int ns_has(const struct nameset *s, const char *name) {
  for (size_t i = 0; i < s->n; i++)
    if (!strcmp(s->v[i], name))
      return 1;
  return 0;
}

/* -------------------------------------------------------------------- config */

/* Candidate names. Inside a git work tree they are advisory (the repo's
 * ignore rules govern unless strictNames); they MUST match outside one.
 * `.cargo` is deliberately absent: it is a configuration directory (a repo may
 * commit .cargo/config.toml) and cargo's output lands in target/ anyway; a
 * repo that ignores .cargo/ gets it redirected through the gitignore gate. */
static const char *default_names[] = {".venv", "venv",  "node_modules", "target",
                                      ".cache", "__pycache__", ".direnv",  ".nox",
                                      ".mypy_cache", ".pytest_cache", ".ruff_cache",
                                      ".build", NULL};

/* Names trusted with NO repository governance: real tool output only - the
 * defaults minus anything ambiguous (build/dist/out never appear at all) or
 * possibly-tracked (.cache and .direnv stay: they are per-user caches/envs,
 * never content a bare directory named that way would lose by moving; a repo
 * can always VETO them by tracking them - inside a repo the ignore gate
 * applies first and tracked wins). */
static const char *default_outside_names[] = {".venv", "venv",         "node_modules", "target",
                                              ".cache", "__pycache__", ".direnv",      ".nox",
                                              ".mypy_cache", ".pytest_cache", ".ruff_cache",
                                              NULL};

/* Never candidates, whatever the ignore state or the name lists say. */
static const char *default_exclude[] = {".git", "result", NULL};

struct cfg {
  const char *scratch;
  const char *roots[MAX_ROOTS];
  size_t nroots;
  struct nameset names, outside, exclude;
  int strict_names; /* inside a repo: name list AND ignored must match */
  long min_idle;    /* seconds a non-empty dir must be quiet before moving */
  long cache_ttl;   /* gitignore/work-tree cache lifetime */
  int dry_run, verbose;
};

/* ----------------------------------------------------------------- logging */

static void logk(const char *lvl, const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  fprintf(stderr, "scratch-artifacts: %s: ", lvl);
  vfprintf(stderr, fmt, ap);
  fputc('\n', stderr);
  va_end(ap);
}
#define LOGI(...) logk("info", __VA_ARGS__)
#define LOGW(...) logk("warn", __VA_ARGS__)
#define LOGV(C, ...)                \
  do {                              \
    if ((C)->verbose)               \
      logk("keep", __VA_ARGS__);    \
  } while (0)

static void die(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  fprintf(stderr, "scratch-artifacts: error: ");
  vfprintf(stderr, fmt, ap);
  fprintf(stderr, ": %s\n", strerror(errno));
  va_end(ap);
  exit(1);
}

/* ------------------------------------------------------------- allocation */

static void *xmalloc(size_t n) {
  void *p = malloc(n ? n : 1);
  if (!p) {
    errno = ENOMEM;
    die("out of memory");
  }
  return p;
}
static void *xrealloc(void *p, size_t n) {
  void *q = realloc(p, n ? n : 1);
  if (!q) {
    errno = ENOMEM;
    die("out of memory");
  }
  return q;
}
static char *xstrdup(const char *s) {
  size_t l = strlen(s) + 1;
  char *p = xmalloc(l);
  memcpy(p, s, l);
  return p;
}
static char *xasprintf(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  char *p = NULL;
  if (vasprintf(&p, fmt, ap) < 0 || !p) {
    errno = ENOMEM;
    die("out of memory");
  }
  va_end(ap);
  return p;
}

/* ------------------------------------------------------------ path helpers */

static int path_under(const char *path, const char *prefix) {
  size_t l = strlen(prefix);
  if (strncmp(path, prefix, l) != 0)
    return 0;
  return path[l] == '\0' || path[l] == '/';
}

static const char *base_of(const char *path) {
  const char *slash = strrchr(path, '/');
  return slash ? slash + 1 : path;
}

/* Mirror path for a canonical absolute path: <scratch>/<path without '/'>. */
static char *mirror_of(const struct cfg *c, const char *path) {
  return xasprintf("%s%s", c->scratch, path);
}

/* realpath into a malloc'd string (NULL + errno on failure). */
static char *canon(const char *path) { return realpath(path, NULL); }

/* strip a trailing '/' in place (option values: "/scratch/artifacts/" is the
 * same root as "/scratch/artifacts", and path_under/mirror_of assume none). */
static void rstrip_slash(char *s) {
  size_t l = strlen(s);
  while (l > 1 && s[l - 1] == '/')
    s[--l] = '\0';
}

/* ------------------------------------------------------------------- caches */

/* Two fixed-table TTL caches: work-tree top for a directory, and the
 * gitignore verdict for a candidate. Keyed by path; a collision just
 * re-checks (one lstat ladder / one cached git batch is cheap) and the TTL
 * bounds staleness after a .gitignore edit or a fresh `git init`. NULL value
 * means a cached NO. */
#define CACHE_N 8192
struct cent {
  char *key;
  char *val;
  time_t exp;
};
static struct cent repo_cache[CACHE_N], ignore_cache[CACHE_N];

static size_t hash_str(const char *s) {
  size_t h = 1469598103934665603ULL;
  for (; *s; s++)
    h = (h ^ (unsigned char)*s) * 1099511628211ULL;
  return h;
}

/* The entry for `key` if live, else a slot usable for insertion. */
static struct cent *cache_slot(struct cent *tab, const char *key) {
  size_t i0 = hash_str(key) & (CACHE_N - 1), i = i0;
  time_t now = time(NULL);
  for (size_t k = 0; k < 8; k++, i = (i + 1) & (CACHE_N - 1)) {
    struct cent *e = tab + i;
    if (!e->key || !strcmp(e->key, key) || e->exp <= now)
      return e;
  }
  return tab + i0; /* all eight live: clobber the home slot */
}

static const char *cache_lookup(struct cent *tab, const char *key, long ttl, int *hit) {
  struct cent *e = cache_slot(tab, key);
  *hit = 0;
  if (e->key && !strcmp(e->key, key) && e->exp > time(NULL)) {
    *hit = 1;
    return e->val;
  }
  (void)ttl;
  return NULL;
}

static void cache_store(struct cent *tab, const char *key, const char *val, long ttl) {
  struct cent *e = cache_slot(tab, key);
  if (e->key) {
    free(e->key);
    free(e->val);
  }
  e->key = xstrdup(key);
  e->val = val ? xstrdup(val) : NULL;
  e->exp = time(NULL) + ttl;
}

/* -------------------------------------------------------------- subprocess */

static int wait_exit(pid_t pid) {
  int st = 0;
  while (waitpid(pid, &st, 0) < 0 && errno == EINTR)
    ;
  return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

/* ------------------------------------------------------- work-tree lookup */

/*
 * repo_top: nearest ancestor of `dir` (inclusive) holding a `.git` entry -
 * rev-parse's own rule, without forking git per event. A `.git` file (linked
 * worktree / submodule) counts the same. The negative answer is cached too:
 * most non-repo candidates are re-asked by every sweep pass.
 * Returns a malloc'd path (caller frees) or NULL.
 */
static char *repo_top(struct cfg *c, const char *dir) {
  int hit;
  const char *cached = cache_lookup(repo_cache, dir, c->cache_ttl, &hit);
  if (hit)
    return cached ? xstrdup(cached) : NULL;
  char *found = NULL;
  char *cur = xstrdup(dir);
  for (;;) {
    char *probe = xasprintf("%s/.git", cur);
    struct stat st;
    int ok = lstat(probe, &st) == 0;
    free(probe);
    if (ok) {
      found = cur;
      break;
    }
    char *slash = strrchr(cur, '/');
    if (!slash)
      break;
    if (slash == cur) {
      if (!strcmp(cur, "/"))
        break;
      cur[1] = '\0';
    } else {
      *slash = '\0';
    }
  }
  cache_store(repo_cache, dir, found, c->cache_ttl);
  if (!found)
    free(cur);
  return found;
}

/* ------------------------------------------------------- the ignore batch */

/*
 * check_ignore_batch: one `git -c safe.directory=* -C <top> check-ignore -z
 * --stdin` for every candidate of one work tree. NUL-separated both ways, so
 * no quoting and no ignore-pattern parsing lives in this file: git's own
 * machinery (.gitignore at every level, .git/info/exclude, core.excludesFile)
 * is the oracle, and it skips anything with tracked content - the "never
 * touch a committed .cargo/" guarantee for free. The trailing '/' makes
 * directory-only patterns ("build/") match.
 *
 * res[i]: 1 ignored, 0 not, -1 unknown (git refused the tree; unknown is
 * never eligible). Output echoes the ignored queries verbatim, so matching is
 * a string compare against the same "<path>/" strings we sent.
 */
static void check_ignore_batch(const char *top, char **paths, size_t n, signed char *res,
                               struct cfg *c) {
  /* One contiguous input buffer: N queries of "<path>/\0". */
  size_t need = 0;
  for (size_t i = 0; i < n; i++)
    need += strlen(paths[i]) + 2;
  char *inbuf = xmalloc(need);
  size_t off = 0;
  for (size_t i = 0; i < n; i++) {
    size_t l = strlen(paths[i]);
    memcpy(inbuf + off, paths[i], l);
    inbuf[off + l] = '/';
    inbuf[off + l + 1] = '\0';
    off += l + 2;
  }

  int in[2], out[2];
  if (pipe(in) < 0 || pipe(out) < 0)
    die("pipe");
  pid_t pid = fork();
  if (pid < 0)
    die("fork");
  if (pid == 0) {
    dup2(in[0], STDIN_FILENO);
    dup2(out[1], STDOUT_FILENO);
    close(in[0]);
    close(in[1]);
    close(out[0]);
    close(out[1]);
    char *argv[] = {(char *)PROG_GIT, "-c", (char *)"safe.directory=*", (char *)"-C",
                    (char *)top, (char *)"check-ignore", (char *)"-z", (char *)"--stdin", NULL};
    execvp(argv[0], argv); /* execvp: honors the bare-name hand-build */
    _exit(127);
  }
  close(in[0]);
  close(out[1]);

  size_t woff = 0;
  while (woff < need) {
    ssize_t w = write(in[1], inbuf + woff, need - woff);
    if (w < 0) {
      if (errno == EINTR)
        continue;
      break; /* EPIPE: git died on the fatal "outside repository" path below */
    }
    woff += (size_t)w;
  }
  free(inbuf);
  close(in[1]);

  char *buf = NULL;
  size_t blen = 0, bcap = 0;
  for (;;) {
    char tmp[8192];
    ssize_t r = read(out[0], tmp, sizeof tmp);
    if (r == 0)
      break;
    if (r < 0) {
      if (errno == EINTR)
        continue;
      die("read git check-ignore stdout");
    }
    if (blen + (size_t)r + 1 > bcap) {
      bcap = (blen + (size_t)r + 1) * 2;
      buf = xrealloc(buf, bcap);
    }
    memcpy(buf + blen, tmp, (size_t)r);
    blen += (size_t)r;
    buf[blen] = '\0';
  }
  close(out[0]);
  int rc = wait_exit(pid);

  if (rc == 127 || rc == -1 || rc >= 128) {
    /* git could not run or refused the tree: UNKNOWN, conservative. */
    LOGW("%s: git check-ignore failed (exit %d); its %zu candidate(s) are left in place", top, rc,
         n);
    for (size_t i = 0; i < n; i++)
      res[i] = -1;
    free(buf);
    return;
  }
  /* rc 0 = something ignored, rc 1 = nothing: the output is exactly the
   * ignored queries. */
  for (size_t i = 0; i < n; i++)
    res[i] = 0;
  for (size_t pos = 0; pos < blen;) {
    char *tok = buf + pos;
    pos += strlen(tok) + 1;
    for (size_t i = 0; i < n; i++) {
      char *q = xasprintf("%s/", paths[i]);
      int m = !strcmp(tok, q);
      free(q);
      if (m)
        res[i] = 1;
    }
  }
  if (c->verbose)
    for (size_t i = 0; i < n; i++)
      LOGV(c, "check-ignore %s -> %d", paths[i], (int)res[i]);
  free(buf);
}

/* --------------------------------------------------------- mirror plumbing */

/* mkdir -p `mirror` EXCLUDING its final component (rename/cp must find the
 * leaf absent; the empty-dir redirect creates the leaf itself), chowning every
 * directory it newly creates to the source owner. Truncating at every '/'
 * yields a strict ancestor, never the leaf (the path carries no trailing
 * '/'), so the loop below creates ancestors only. 0 / -1+errno. */
static int ensure_mirror_parents(const struct cfg *c, const char *mirror, uid_t uid, gid_t gid) {
  size_t slen = strlen(c->scratch);
  char *copy = xstrdup(mirror);
  for (char *p = copy + slen; *p; p++) {
    if (*p != '/')
      continue;
    *p = '\0';
    struct stat st;
    if (lstat(copy, &st) != 0) {
      if (mkdir(copy, 0775) != 0 && errno != EEXIST) {
        int e = errno;
        free(copy);
        errno = e;
        return -1;
      }
      if (chown(copy, uid, gid) != 0 && errno != EPERM && errno != ENOENT) {
        int e = errno;
        free(copy);
        errno = e;
        return -1;
      }
    }
    *p = '/';
  }
  free(copy);
  return 0;
}

/* mkdir -p INCLUDING the leaf: the scratch root itself (the mirror tree is
 * useless without it, and first boot before anything has moved needs it). */
static void make_dirs(const char *path, mode_t mode) {
  char *copy = xstrdup(path);
  for (char *p = copy + 1; *p; p++) {
    if (*p != '/')
      continue;
    *p = '\0';
    mkdir(copy, mode);
    *p = '/';
  }
  mkdir(copy, mode);
  free(copy);
}

static int remove_tree(const char *path) {
  char *argv[] = {(char *)PROG_RM, (char *)"-rf", (char *)path, NULL};
  pid_t pid = fork();
  if (pid < 0)
    return -1;
  if (pid == 0) {
    execvp(argv[0], argv); /* execvp: honors the bare-name hand-build */
    _exit(127);
  }
  return wait_exit(pid) == 0 ? 0 : -1;
}

struct stats {
  long scanned, redirected, moved, merged, deferred, healed, failed;
};

/* Swap-link slot: renameat2(RENAME_EXCHANGE) atomically trades a freshly made
 * symlink with the live directory entry (verified live on 6.18.67, tmpfs AND
 * ZFS, empty and non-empty directories). The temp symlink lives in the SAME
 * directory as the target (rename cannot cross filesystems) and its name
 * carries the original basename so the sweeper can undo an interrupted swap:
 * `.scratch-swap-<name>-<pid>-<counter>`. A crash between the exchange and
 * the follow-up leaves at most one directory with that prefix - inert,
 * self-describing, and reclaimed by the next sweep (see swap_recover). */
static unsigned swap_ctr = 0;
#define SWAP_PREFIX ".scratch-swap-"

static char *swap_link_name(const char *parent, const char *base) {
  return xasprintf("%s/%s%s-%d-%u", parent, SWAP_PREFIX, base, (int)getpid(), swap_ctr++);
}

/* Parse `.scratch-swap-<name>-<pid>-<counter>` into the original basename.
 * Returns malloc'd string or NULL (wrong prefix / too few fields). */
static char *swap_parse_base(const char *swapbase) {
  size_t plen = strlen(SWAP_PREFIX);
  if (strncmp(swapbase, SWAP_PREFIX, plen) != 0)
    return NULL;
  const char *rest = swapbase + plen;
  const char *f1 = strrchr(rest, '-'); /* counter field */
  if (!f1 || f1 == rest)
    return NULL;
  char *head = xstrdup(rest);
  head[f1 - rest] = '\0';
  const char *f2 = strrchr(head, '-'); /* pid field */
  if (!f2 || f2 == head) {
    free(head);
    return NULL;
  }
  char *name = xstrdup(head);
  name[f2 - head] = '\0';
  free(head);
  return name;
}

/* True if `dir` (known-existing directory) is empty. */
static int dir_is_empty(const char *dir) {
  DIR *d = opendir(dir);
  if (!d)
    return 0;
  struct dirent *de;
  int empty = 1;
  while ((de = readdir(d)))
    if (strcmp(de->d_name, ".") && strcmp(de->d_name, "..")) {
      empty = 0;
      break;
    }
  closedir(d);
  return empty;
}

/* Copy `src` (a directory) INTO an existing `dst` directory (contents merge,
 * same-named files: src wins), then remove src. Used both for the post-swap
 * content carry and for the mirror-existed merge. cp -a crosses filesystems,
 * which the mirror needs by design (scratch is its own dataset). */
static int carry_into(const char *src, const char *dst) {
  char *dot = xasprintf("%s/.", src);
  char *argv[] = {(char *)PROG_CP, (char *)"-a", dot, (char *)dst, NULL};
  pid_t pid = fork();
  int rc = -1;
  if (pid == 0) {
    execvp(argv[0], argv); /* execvp: honors the bare-name hand-build */
    _exit(127);
  } else if (pid > 0)
    rc = wait_exit(pid) == 0 ? 0 : -1;
  free(dot);
  if (rc != 0)
    return -1;
  return remove_tree(src);
}

/*
 * redirect: park `path` (real directory, canonical absolute) in the mirror and
 * leave a symlink back. The vacate is ONE renameat2(RENAME_EXCHANGE): a
 * temporary symlink to the pre-created empty mirror is traded with the
 * directory entry atomically, so `path` is NEVER momentarily absent - the
 * rmdir/symlink sequence this replaces reproduced a builder-visible ENOENT
 * under a 300-mkdir burst ("No such file or directory" in the creator), which
 * is why the exchange is the primary path. A creator that wrote into the
 * directory inside the decide->swap window is handled after the fact: if the
 * swapped-out copy is young the swap is rolled back (second exchange, same
 * inodes, open fds unaffected) and deferred; an idle or pre-accepted move
 * carries the contents into the mirror. Cross-filesystem is the normal case
 * (/ on zroot/root, /scratch its own dataset): the exchange stays inside the
 * source directory, only the content carry touches the mirror filesystem.
 *
 * Returns 1 = redirected/moved, 0 = nothing to do, -1 = failure or deferral.
 */
static int redirect_dir(struct cfg *c, const char *path, struct stats *st) {
  struct stat src_st;
  if (lstat(path, &src_st) != 0)
    return 0; /* vanished under us: nothing to do */
  if (!S_ISDIR(src_st.st_mode))
    return 0; /* a symlink redirect already in place, or not ours: never follow */

  char *mirror = mirror_of(c, path);
  struct stat m_st;
  int mirror_exists = lstat(mirror, &m_st) == 0;
  int rc = -1;

  if (mirror_exists && !S_ISDIR(m_st.st_mode)) {
    LOGW("mirror path %s exists and is not a directory; refusing to touch %s", mirror, path);
    st->failed++;
    goto out;
  }

  if (c->dry_run) {
    LOGI("dry-run: would redirect %s -> %s", path, mirror);
    st->redirected++;
    rc = 1;
    goto out;
  }

  int was_empty = dir_is_empty(path);
  time_t now = time(NULL);
  int young = !was_empty && now - src_st.st_mtime < c->min_idle;
  if (young) {
    LOGI("deferred %s (non-empty, written %llds ago; the next sweep moves it once idle)", path,
         (long long)(now - src_st.st_mtime));
    st->deferred++;
    goto out;
  }

  /* The mirror must exist BEFORE the exchange so the swapped-in symlink
   * resolves the instant the creator's next lookup lands. */
  int mirror_is_new = 0;
  if (!mirror_exists) {
    if (ensure_mirror_parents(c, mirror, src_st.st_uid, src_st.st_gid) != 0) {
      LOGW("mkdir -p %s failed: %s", mirror, strerror(errno));
      st->failed++;
      goto out;
    }
    if (mkdir(mirror, src_st.st_mode & 07777) != 0 && errno != EEXIST) {
      LOGW("mkdir %s failed: %s", mirror, strerror(errno));
      st->failed++;
      goto out;
    }
    mirror_is_new = 1;
    if (chown(mirror, src_st.st_uid, src_st.st_gid) != 0 && errno != EPERM)
      LOGW("chown %s: %s", mirror, strerror(errno));
    if (chmod(mirror, src_st.st_mode & 07777) != 0)
      LOGW("chmod %s: %s", mirror, strerror(errno));
    mirror_exists = 1;
  }

  const char *slash = strrchr(path, '/');
  char *parent = (slash && slash != path) ? xasprintf("%.*s", (int)(slash - path), path)
                                          : xstrdup("/");
  char *swap = swap_link_name(parent, base_of(path));

  if (symlink(mirror, swap) == 0) {
    if (renameat2(AT_FDCWD, swap, AT_FDCWD, path, RENAME_EXCHANGE) == 0) {
      /* path is the symlink now; the former directory lives at `swap`.
       * Re-examine: the creator may have raced in after the emptiness
       * check above. */
      if (dir_is_empty(swap)) {
        if (rmdir(swap) != 0)
          LOGW("rmdir %s after swap failed: %s", swap, strerror(errno));
        LOGI("redirected %s -> %s", path, mirror);
        st->redirected++;
        rc = 1;
      } else {
        struct stat sw_st;
        int rolled = 0;
        if (lstat(swap, &sw_st) == 0 && now - sw_st.st_mtime < c->min_idle &&
            renameat2(AT_FDCWD, swap, AT_FDCWD, path, RENAME_EXCHANGE) == 0) {
          unlink(swap); /* back to a plain dangling temp: ours, safe to drop */
          if (mirror_is_new && rmdir(mirror) != 0 && errno == ENOTEMPTY)
            rolled = -1; /* content followed the symlink into the mirror: keep going below */
          else
            rolled = 1;
        }
        if (rolled == -1) {
          /* Rolled back, but content already followed the symlink into the
           * fresh mirror: the directory at `path` is restored and the mirror
           * holds the race's writes - merge resolves it on the next sweep. */
          LOGI("deferred %s (rollback raced; mirror holds the early writes, sweep merges)",
               path);
          st->deferred++;
          free(swap);
          free(parent);
          goto out;
        }
        if (rolled == 1) {
          /* A creator raced in between the emptiness check and the exchange
           * and is still writing (young mtime): swap the very same inodes
           * back - open fds never noticed either swap - and defer until the
           * build quiets down. */
          LOGI("deferred %s (creator raced into the swap window)", path);
          st->deferred++;
          free(swap);
          free(parent);
          goto out;
          /* rolled == 0 (or a raced rollback): the content lives in the swap
           and path is the symlink - carry it into the mirror (empty) or
           merge it in (an interrupted earlier redirect left content there;
           same-named files here win, they are the newer build). */
        } else if (dir_is_empty(mirror)) {
          if (carry_into(swap, mirror) == 0) {
            LOGI("moved %s -> %s and linked it back", path, mirror);
            st->moved++;
            rc = 1;
          } else {
            LOGW("carrying %s into %s failed; leaving the swap for the next sweep", swap, mirror);
            st->failed++;
          }
        } else {
          LOGW("merging %s into existing mirror %s (same-named files in the mirror lose)", path,
               mirror);
          if (carry_into(swap, mirror) == 0) {
            LOGI("merged %s into %s and linked it back", path, mirror);
            st->merged++;
            rc = 1;
          } else {
            LOGW("merge into %s failed; leaving the swap for the next sweep", mirror);
            st->failed++;
          }
        }
      }
      free(swap);
      free(parent);
      goto out;
    }
    /* Exchange failed. ENOTEMPTY-ish states are impossible for EXCHANGE
     * (both entries exist by construction); anything else falls through to
     * the legacy sequence. Young-race rollback lives below. */
    LOGV(c, "renameat2(RENAME_EXCHANGE) on %s failed: %s; legacy vacate", path, strerror(errno));
    unlink(swap);
  } else {
    LOGV(c, "swap symlink %s failed: %s; legacy vacate", swap, strerror(errno));
    unlink(swap);
  }
  free(swap);
  free(parent);

  /* ---- legacy fallback (kernel without RENAME_EXCHANGE): path is absent
   * for one syscall here, which is the known ceiling without exchange. ---- */
  if (was_empty && rmdir(path) == 0) {
    if (symlink(mirror, path) == 0) {
      LOGI("redirected %s -> %s (legacy vacate)", path, mirror);
      st->redirected++;
      rc = 1;
      goto out;
    }
    if (errno != EEXIST) {
      LOGW("symlink %s -> %s failed: %s (directory restored; the next sweep retries)", path,
           mirror, strerror(errno));
      mkdir(path, src_st.st_mode);
      if (mirror_is_new)
        rmdir(mirror);
      st->failed++;
      goto out;
    }
    /* EEXIST: creator re-created it; leave for the next sweep. */
    LOGI("deferred %s (creator re-created inside the vacate window)", path);
    st->deferred++;
    if (mirror_is_new)
      rmdir(mirror);
    goto out;
  }
  if (!was_empty) {
    /* Non-empty legacy move: cp the tree into the mirror, vacate, link.
     * (rename() cannot work: same name cannot merge, mirror is another fs.) */
    if (!dir_is_empty(mirror))
      LOGW("merging %s into existing mirror %s (same-named files in the mirror lose)", path,
           mirror);
    if (carry_into(path, mirror) == 0) {
      if (symlink(mirror, path) == 0) {
        LOGI("moved %s -> %s and linked it back (legacy)", path, mirror);
        st->moved++;
        rc = 1;
      } else {
        LOGW("symlink %s -> %s failed: %s (contents are in the mirror; next sweep re-links)",
             path, mirror, strerror(errno));
        st->failed++;
      }
    } else {
      LOGW("legacy copy of %s into %s failed", path, mirror);
      st->failed++;
    }
    goto out;
  }
  /* Empty but rmdir refused (creator raced): defer. */
  if (was_empty && rc == -1) {
    LOGI("deferred %s (creator raced the legacy vacate)", path);
    st->deferred++;
    if (mirror_is_new)
      rmdir(mirror);
  }
  goto out;
out:
  free(mirror);
  return rc;
}

/*
 * swap_recover: reclaim one `.scratch-swap-*` directory left by a crash
 * between the exchange and the content carry. The swap lives in `parent`
 * and encodes the original basename; its content belongs to
 * mirror_of(parent/<basename>) IF that path is the matching symlink.
 * Anything else (symlink missing/moved, tree deleted) is left untouched -
 * the prefix is ours, but the bytes inside were the user's.
 */
static void swap_recover(struct cfg *c, const char *parent, const char *swapbase,
                         struct stats *st) {
  char *base = swap_parse_base(swapbase);
  if (!base)
    return;
  char *origin = xasprintf("%s/%s", parent, base);
  char *target = mirror_of(c, origin);
  char *swap = xasprintf("%s/%s", parent, swapbase);
  char rl[PATH_MAX];
  ssize_t n = readlink(origin, rl, sizeof rl - 1);
  if (n > 0) {
    rl[n] = '\0';
    if (!strcmp(rl, target)) {
      /* The swap holds the authoritative bytes; if the mirror vanished with
       * the crash (or a cleanup raced it), re-create it before carrying. */
      if (!c->dry_run) {
        struct stat ms;
        if (stat(target, &ms) != 0) {
          /* Ownership: the swap directory IS the user's original artifact
           * directory (the exchange moved it), so its owner owns the mirror.
           * NOT origin - that is the dangling symlink we are repairing. */
          struct stat os;
          int have_owner = lstat(swap, &os) == 0;
          if (have_owner)
            ensure_mirror_parents(c, target, os.st_uid, os.st_gid);
          else {
            char *sp = strrchr(target, '/');
            if (sp) {
              char *par = xasprintf("%.*s", (int)(sp - target), target);
              struct stat ps;
              if (stat(par, &ps) == 0)
                ensure_mirror_parents(c, target, ps.st_uid, ps.st_gid);
              free(par);
            }
          }
          if (mkdir(target, have_owner ? (os.st_mode & 07777) : 0775) != 0 && errno != EEXIST) {
            LOGW("could not re-create mirror %s for swap recovery: %s", target, strerror(errno));
            st->failed++;
            goto swapout;
          }
          if (have_owner) {
            if (chown(target, os.st_uid, os.st_gid) != 0 && errno != EPERM)
              LOGW("chown %s: %s", target, strerror(errno));
            if (chmod(target, os.st_mode & 07777) != 0)
              LOGW("chmod %s: %s", target, strerror(errno));
          }
        }
      }
      if (c->dry_run) {
        LOGI("dry-run: would recover swap %s into %s", swap, target);
      } else if (carry_into(swap, target) == 0) {
        LOGI("recovered interrupted swap %s into %s", swap, target);
        st->healed++;
      } else {
        LOGW("could not recover swap %s; leaving it in place", swap);
        st->failed++;
      }
    }
  }
swapout:
  free(swap);
  free(target);
  free(origin);
  free(base);
}

/* --------------------------------------------------------------- the gate */

/* A directory that directly contains .git is a work tree (nested repo,
 * submodule checkout), not build output - even if some parent pattern matches
 * its name. */
static int contains_git(const char *path) {
  char *probe = xasprintf("%s/.git", path);
  struct stat st;
  int has = lstat(probe, &st) == 0;
  free(probe);
  return has;
}

/*
 * Cheap half of the gate - no git involved. Returns 1 = may be eligible (the
 * gitignore verdict may still be needed and demanded), 0 = never. *top_out
 * receives the work-tree root (malloc'd, ownership to the caller) or NULL.
 */
static int gate_name(struct cfg *c, const char *path, char **top_out) {
  *top_out = NULL;
  const char *base = base_of(path);
  if (ns_has(&c->exclude, base))
    return 0;
  if (path_under(path, c->scratch))
    return 0;
  char *top = repo_top(c, path);
  if (!top) {
    if (!ns_has(&c->outside, base))
      return 0;
    if (contains_git(path))
      return 0;
    return 1;
  }
  *top_out = top;
  if (c->strict_names && !ns_has(&c->names, base))
    return 0;
  if (contains_git(path))
    return 0;
  return 1;
}

/* Full verdict once git answered: inside a repo the ignore state decides
 * (plus the name list under strictNames); outside, gate_name already did. */
static int eligible_with_verdict(struct cfg *c, const char *path, const char *top, int ignored) {
  if (!top)
    return 1;
  if (ignored < 0)
    return 0; /* git could not answer: move nothing */
  if (c->strict_names)
    return ignored && ns_has(&c->names, base_of(path));
  return ignored;
}

/* ----------------------------------------------------------- batch engine */

struct batch {
  char **path;
  char **top; /* NULL = outside any repo */
  size_t n;
};

static void batch_reset(struct batch *b) {
  for (size_t i = 0; i < b->n; i++) {
    free(b->path[i]);
    free(b->top[i]);
  }
  b->n = 0;
}

static void batch_add(struct batch *b, const char *path, char *top) {
  b->path = xrealloc(b->path, (b->n + 1) * sizeof *b->path);
  b->top = xrealloc(b->top, (b->n + 1) * sizeof *b->top);
  b->path[b->n] = xstrdup(path);
  b->top[b->n] = top; /* takes ownership */
  b->n++;
}

/* One git check-ignore per work tree represented (cache-absorbed), then
 * redirect everything the verdict allows. */
static void batch_flush(struct cfg *c, struct batch *b, struct stats *st) {
  for (size_t i = 0; i < b->n;) {
    /* Contiguous slice sharing one work tree (or the out-of-repo group). */
    size_t j = i + 1;
    while (j < b->n && ((!b->top[i] && !b->top[j]) ||
                        (b->top[i] && b->top[j] && !strcmp(b->top[i], b->top[j]))))
      j++;
    size_t slice = j - i;
    signed char *verdict = xmalloc(slice);
    char **ask = xmalloc(slice * sizeof *ask);
    size_t *askidx = xmalloc(slice * sizeof *askidx);
    size_t nask = 0;
    int hit;
    for (size_t k = 0; k < slice; k++) {
      if (!b->top[i + k]) {
        verdict[k] = 1; /* outside a repo: gate_name already decided */
        continue;
      }
      const char *cv = cache_lookup(ignore_cache, b->path[i + k], c->cache_ttl, &hit);
      if (hit) {
        verdict[k] = cv ? 1 : 0;
        continue;
      }
      ask[nask] = b->path[i + k];
      askidx[nask] = k;
      nask++;
    }
    if (nask) {
      signed char *sub = xmalloc(nask);
      check_ignore_batch(b->top[i], ask, nask, sub, c);
      for (size_t k = 0; k < nask; k++) {
        verdict[askidx[k]] = sub[k];
        /* Only real answers get cached; "unknown" must be re-asked so a
         * transient git failure cannot freeze a wrong verdict for a TTL. */
        if (sub[k] >= 0)
          cache_store(ignore_cache, ask[k], sub[k] ? "1" : NULL, c->cache_ttl);
      }
      free(sub);
    }
    for (size_t k = 0; k < slice; k++) {
      if (!eligible_with_verdict(c, b->path[i + k], b->top[i + k], verdict[k])) {
        LOGV(c, "keeping %s", b->path[i + k]);
        continue;
      }
      redirect_dir(c, b->path[i + k], st);
    }
    free(verdict);
    free(ask);
    free(askidx);
    i = j;
  }
  batch_reset(b);
}

/* -------------------------------------------------------------- sweep mode */

static void swap_recover(struct cfg *c, const char *parent, const char *swapbase,
                         struct stats *st);

static void sweep_walk(struct cfg *c, const char *dir, dev_t rootdev, struct batch *b,
                       struct stats *st) {
  DIR *d = opendir(dir);
  if (!d) {
    LOGV(c, "unreadable %s: %s", dir, strerror(errno));
    return;
  }
  struct dirent *de;
  while ((de = readdir(d))) {
    if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..") || !strcmp(de->d_name, ".git"))
      continue;
    if (!strncmp(de->d_name, SWAP_PREFIX, strlen(SWAP_PREFIX))) {
      /* Interrupted redirect (crash between the exchange and the carry):
       * reclaim it before anything else looks at this directory. */
      swap_recover(c, dir, de->d_name, st);
      continue;
    }
    char *child = xasprintf("%s/%s", dir, de->d_name);
    struct stat stt;
    if (lstat(child, &stt) != 0) {
      free(child);
      continue;
    }
    st->scanned++;
    if (S_ISLNK(stt.st_mode)) {
      /* A dangling redirect symlink is the residue of the supported cleanup
       * (`rm -rf <mirror>`): re-create the mirror dir so the path resolves
       * again. Any other symlink is the user's business. */
      char *tgt = mirror_of(c, child);
      char rl[PATH_MAX];
      ssize_t n = readlink(child, rl, sizeof rl - 1);
      if (n > 0) {
        rl[n] = '\0';
        struct stat ms;
        if (n == (ssize_t)strlen(tgt) && !strncmp(rl, tgt, (size_t)n) && lstat(tgt, &ms) != 0) {
          if (!c->dry_run) {
            ensure_mirror_parents(c, tgt, stt.st_uid, stt.st_gid);
            if (mkdir(tgt, 0775) == 0 && chown(tgt, stt.st_uid, stt.st_gid) != 0 &&
                errno != EPERM)
              LOGV(c, "chown %s: %s", tgt, strerror(errno));
          }
          LOGI("healed dangling redirect %s (re-created %s)", child, tgt);
          st->healed++;
        }
      }
      free(tgt);
      free(child);
      continue;
    }
    if (!S_ISDIR(stt.st_mode) || stt.st_dev != rootdev) {
      if (S_ISDIR(stt.st_mode))
        LOGV(c, "different filesystem, not descending into %s", child);
      free(child);
      continue;
    }
    char *top = NULL;
    if (gate_name(c, child, &top)) {
      batch_add(b, child, top);
      if (b->n >= BATCH)
        batch_flush(c, b, st);
      free(child);
      continue; /* never descend into a candidate */
    }
    free(top);
    if (b->n >= BATCH)
      batch_flush(c, b, st);
    sweep_walk(c, child, rootdev, b, st);
    free(child);
  }
  closedir(d);
}

static int cmd_sweep(struct cfg *c) {
  struct stats st = {0};
  struct batch b = {0};
  for (size_t r = 0; r < c->nroots; r++) {
    char *root = canon(c->roots[r]);
    if (!root) {
      LOGW("root %s: %s", c->roots[r], strerror(errno));
      continue;
    }
    if (path_under(root, c->scratch)) {
      LOGW("root %s is inside the mirror %s: refusing (self-events)", root, c->scratch);
      free(root);
      continue;
    }
    struct stat rs;
    if (stat(root, &rs) != 0 || !S_ISDIR(rs.st_mode)) {
      LOGW("root %s is not a directory", root);
      free(root);
      continue;
    }
    sweep_walk(c, root, rs.st_dev, &b, &st);
    free(root);
  }
  batch_flush(c, &b, &st);
  LOGI("sweep done: %ld scanned, %ld redirected, %ld moved, %ld merged, %ld healed, %ld deferred, "
       "%ld failed%s",
       st.scanned, st.redirected, st.moved, st.merged, st.healed, st.deferred, st.failed,
       c->dry_run ? " (dry-run)" : "");
  return st.failed > 0 ? 1 : 0;
}

/* -------------------------------------------------------------- watch mode */

/* Watch-mode root filter: the mark is filesystem-wide (FAN_CREATE demands it),
 * so events arrive for the WHOLE source filesystem - /etc, /nix lives, every
 * home directory. Only paths under one of the configured roots are ours;
 * everything else is dropped here, before any name or git work. */
static int under_some_root(struct cfg *c, const char *path) {
  for (size_t r = 0; r < c->nroots; r++)
    if (path_under(path, c->roots[r]))
      return 1;
  return 0;
}

/* Resolve a struct file_handle to its current path through open_by_handle_at
 * (needs CAP_DAC_READ_SEARCH: the unit is a plain root service). A handle
 * belonging to another filesystem returns EXDEV - the caller tries the next
 * mount fd. */
static char *handle_path(int mount_fd, const struct file_handle *fh, int *err) {
  int fd = open_by_handle_at(mount_fd, (struct file_handle *)fh, O_PATH);
  if (fd < 0) {
    *err = errno;
    return NULL;
  }
  *err = 0;
  char link[64];
  snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
  char *raw = xmalloc(PATH_MAX);
  ssize_t n = readlink(link, raw, PATH_MAX - 1);
  char *out = NULL;
  if (n > 0) {
    raw[n] = '\0';
    out = xstrdup(raw);
  }
  free(raw);
  close(fd);
  return out;
}

static int cmd_watch(struct cfg *c) {
  if (c->nroots == 0) {
    fprintf(stderr, "scratch-artifacts: error: watch needs at least one --root\n");
    return 2;
  }
  /* FAN_CLASS_NOTIF: these events are informational - the kernel never waits
   * on us, and we cannot veto the mkdir (the ceiling; see the file header).
   * FID + DIR_FID + NAME_FID: a create arrives as (parent handle, name). */
  int fan = fanotify_init(FAN_CLASS_NOTIF | FAN_REPORT_FID | FAN_REPORT_DIR_FID |
                              FAN_REPORT_NAME_FID | FAN_REPORT_CLOEXEC,
                          O_RDONLY | O_CLOEXEC);
  if (fan < 0)
    die("fanotify_init (needs CAP_SYS_ADMIN; kernel with CONFIG_FANOTIFY)");

  int mount_fd[MAX_ROOTS];
  size_t nmounts = 0;

  for (size_t r = 0; r < c->nroots; r++) {
    char *root = canon(c->roots[r]);
    if (!root) {
      fprintf(stderr, "scratch-artifacts: error: root %s: %s\n", c->roots[r], strerror(errno));
      return 1;
    }
    /* Keep the canonical spelling in cfg: events resolve through
     * open_by_handle_at (already canonical), and under_some_root must compare
     * like with like. */
    c->roots[r] = root;
    if (path_under(root, c->scratch)) {
      fprintf(stderr, "scratch-artifacts: error: root %s is inside the mirror %s: self-event "
                      "loop\n",
              root, c->scratch);
      return 1;
    }
    /* FAN_CREATE/FAN_MOVED_TO need FAN_MARK_FILESYSTEM (inode marks are not
     * supported for them) AND FAN_ONDIR in the mask: directory-creation
     * events are a distinct, markable event type (verified live on 6.18.67 -
     * without it the queue stays empty and the daemon looks healthy while
     * seeing nothing). */
    uint64_t mask = FAN_CREATE | FAN_MOVED_TO | FAN_ONDIR;
    if (fanotify_mark(fan, FAN_MARK_ADD | FAN_MARK_FILESYSTEM, mask, AT_FDCWD, root) != 0)
      die("fanotify_mark %s (FAN_CREATE needs kernel >= 5.1, FAN_MARK_FILESYSTEM too)", root);
    /* open_by_handle_at's mount fd must be a plain readable directory fd -
     * an O_PATH fd is rejected with EBADF (verified live on 6.18.67). */
    if (nmounts < MAX_ROOTS) {
      int mfd = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
      if (mfd < 0)
        die("open %s for handle resolution", root);
      mount_fd[nmounts++] = mfd;
    }
    LOGI("watching %s (filesystem-wide FAN_CREATE|FAN_MOVED_TO)", root);
    /* root stays referenced by c->roots[] for the under_some_root filter. */
  }

  struct batch b = {0};
  struct stats st = {0};
  char *buf = xmalloc(128 * 1024);
  for (;;) {
    ssize_t len = read(fan, buf, 128 * 1024);
    if (len < 0) {
      if (errno == EINTR)
        continue;
      die("read fanotify queue");
    }
    struct fanotify_event_metadata *md = (struct fanotify_event_metadata *)buf;
    while (FAN_EVENT_OK(md, len)) {
      if (md->vers != FANOTIFY_METADATA_VERSION) {
        fprintf(stderr, "scratch-artifacts: error: fanotify ABI mismatch\n");
        return 1;
      }
      if (md->mask & FAN_Q_OVERFLOW)
        LOGW("fanotify queue OVERFLOW: creates lost while the queue was full are recovered by "
             "the next sweep");
      if (!(md->mask & (FAN_CREATE | FAN_MOVED_TO))) {
        md = FAN_EVENT_NEXT(md, len);
        continue;
      }
      /* Directory variant only (measured on 6.18.67: the ONDIR mark still
       * delivers plain-file MOVED_TO - docker's state churn on the same fs
       * - so filter the bit here, before any handle resolution: a created
       * regular file can never be an artifact directory). */
      if (!(md->mask & FAN_ONDIR)) {
        if (md->fd >= 0)
          close(md->fd);
        md = FAN_EVENT_NEXT(md, len);
        continue;
      }
      /* Walk the info records: parent dir (+name) and/or the object itself. */
      char *parent = NULL, *own = NULL, *name = NULL;
      struct fanotify_event_info_header *info = (struct fanotify_event_info_header *)(md + 1);
      char *end = (char *)md + md->event_len;
      while ((char *)info + sizeof *info <= end) {
        char *irend = (char *)info + info->len;
        if (info->len < sizeof *info || irend > end)
          break;
        if (info->info_type == FAN_EVENT_INFO_TYPE_DFID ||
            info->info_type == FAN_EVENT_INFO_TYPE_DFID_NAME ||
            info->info_type == FAN_EVENT_INFO_TYPE_NEW_DFID_NAME ||
            info->info_type == FAN_EVENT_INFO_TYPE_FID) {
          struct fanotify_event_info_fid *ffid = (struct fanotify_event_info_fid *)info;
          struct file_handle *fh = (struct file_handle *)ffid->handle;
          if (irend >= (char *)fh + sizeof *fh &&
              irend >= (char *)fh->f_handle + fh->handle_bytes) {
            char *p = NULL;
            for (size_t m = 0; m < nmounts && !p; m++) {
              int err = 0;
              p = handle_path(mount_fd[m], fh, &err);
              if (!p && c->verbose)
                LOGV(c, "handle (type %d bytes %u) on mount %zu: %s", fh->handle_type,
                     fh->handle_bytes, m, strerror(err));
            }
            if (p) {
              if (info->info_type == FAN_EVENT_INFO_TYPE_FID) {
                free(own);
                own = p;
              } else {
                free(parent);
                parent = p;
                if (info->info_type == FAN_EVENT_INFO_TYPE_DFID_NAME ||
                    info->info_type == FAN_EVENT_INFO_TYPE_NEW_DFID_NAME) {
                  char *nb = (char *)fh->f_handle + fh->handle_bytes;
                  if (nb < irend && *nb) {
                    free(name);
                    name = xstrdup(nb);
                  }
                }
              }
            }
          }
        }
        info = (struct fanotify_event_info_header *)irend;
      }
      char *path = NULL;
      if (parent && name)
        path = xasprintf("%s/%s", parent, name);
      else if (own)
        path = xstrdup(own);
      free(parent);
      free(own);
      free(name);
      if (c->verbose)
        LOGV(c, "event mask=0x%llx resolved=%s", (unsigned long long)md->mask,
             path ? path : "(unresolved)");
      if (md->fd >= 0)
        close(md->fd);
      if (path) {
        char *cp = canon(path);
        free(path);
        if (cp) {
          if (under_some_root(c, cp)) {
            char *top = NULL;
            if (gate_name(c, cp, &top)) {
              batch_add(&b, cp, top);
              if (b.n >= BATCH)
                batch_flush(c, &b, &st);
            } else {
              free(top);
              LOGV(c, "event on %s: not a candidate", cp);
            }
          }
          free(cp);
        }
      }
      md = FAN_EVENT_NEXT(md, len);
    }
    /* Drain-complete: one git batch (at most) per burst, then act. */
    if (b.n)
      batch_flush(c, &b, &st);
  }
  return 0;
}

/* ------------------------------------------------------------------- usage */

static void usage(FILE *f) {
  fputs("usage: scratch-artifacts <watch|sweep> [options]\n"
        "\n"
        "  --root DIR       watch/reconcile this tree (repeatable; required)\n"
        "  --scratch DIR    mirror root (default /scratch/artifacts)\n"
        "  --name NAME      candidate name inside repos (repeatable; replaces defaults)\n"
        "  --outside NAME   name trusted with no git governance (repeatable)\n"
        "  --exclude NAME   never a candidate (repeatable; default: .git result)\n"
        "  --strict-names   inside a repo the name list must match too\n"
        "  --min-idle SEC   quiet time before moving a non-empty dir (default 300)\n"
        "  --cache-ttl SEC  gitignore/work-tree cache lifetime (default 300)\n"
        "  --dry-run        log what would happen, change nothing\n"
        "  --verbose        also log every directory the gate keeps\n",
        f);
}

int main(int argc, char **argv) {
  setvbuf(stderr, NULL, _IOLBF, 0);
  if (argc < 2) {
    usage(stderr);
    return 2;
  }
  const char *mode = argv[1];
  if (strcmp(mode, "watch") && strcmp(mode, "sweep") && strcmp(mode, "--help") &&
      strcmp(mode, "-h")) {
    usage(stderr);
    return 2;
  }
  struct cfg c = {0};
  c.scratch = "/scratch/artifacts";
  c.min_idle = 300;
  c.cache_ttl = 300;
  int defaulted_names = 1;
  struct nameset given_names = {0}, given_out = {0}, given_ex = {0};

  static struct option opts[] = {
      {"root", required_argument, 0, 'r'}, {"scratch", required_argument, 0, 's'},
      {"name", required_argument, 0, 'n'}, {"outside", required_argument, 0, 'o'},
      {"exclude", required_argument, 0, 'x'}, {"strict-names", no_argument, 0, 'S'},
      {"min-idle", required_argument, 0, 'm'}, {"cache-ttl", required_argument, 0, 'T'},
      {"dry-run", no_argument, 0, 'N'}, {"verbose", no_argument, 0, 'v'},
      {"help", no_argument, 0, 'h'}, {0, 0, 0, 0},
  };
  optind = 2;
  int opt;
  while ((opt = getopt_long(argc, argv, "+r:s:n:o:x:Sm:T:Nvh", opts, NULL)) != -1) {
    switch (opt) {
    case 'r':
      if (c.nroots == MAX_ROOTS)
        die("too many --root");
      c.roots[c.nroots++] = optarg;
      break;
    case 's':
      /* rstrip in place: argv strings are writable, and c.scratch keeps
       * pointing at the (stripped) option value for the rest of the run. */
      rstrip_slash(optarg);
      c.scratch = optarg;
      break;
    case 'n':
      defaulted_names = 0;
      ns_add(&given_names, optarg);
      break;
    case 'o':
      ns_add(&given_out, optarg);
      break;
    case 'x':
      ns_add(&given_ex, optarg);
      break;
    case 'S':
      c.strict_names = 1;
      break;
    case 'm':
      c.min_idle = atol(optarg);
      break;
    case 'T':
      c.cache_ttl = atol(optarg);
      break;
    case 'N':
      c.dry_run = 1;
      break;
    case 'v':
      c.verbose = 1;
      break;
    default:
      usage(stderr);
      return 2;
    }
  }
  if (c.scratch[0] != '/') {
    fprintf(stderr, "scratch-artifacts: error: --scratch must be absolute\n");
    return 2;
  }
  /* The mirror root takes the canonical spelling too: candidates arrive
   * realpath'd from both modes and path_under must compare like with like.
   * Create it when missing (first boot before anything has moved). */
  make_dirs(c.scratch, 0775);
  char *scratch_real = canon(c.scratch);
  if (scratch_real)
    c.scratch = scratch_real;
  if (defaulted_names) {
    ns_from_array(&c.names, default_names);
    ns_from_array(&c.outside, default_outside_names);
  } else {
    /* --name replaces the in-repo list; the bare (no-repo) list is --outside
     * when given, else the same names - explicit on the command line, so a
     * hand-tester who passes --name build gets exactly what they asked for.
     * The Nix module always renders BOTH lists explicitly. */
    c.names = given_names;
    c.outside = given_out.n ? given_out : given_names;
  }
  if (given_ex.n)
    c.exclude = given_ex;
  else
    ns_from_array(&c.exclude, default_exclude);

  if (!strcmp(mode, "watch"))
    return cmd_watch(&c);
  if (!strcmp(mode, "sweep"))
    return cmd_sweep(&c);
  usage(stdout);
  return 0;
}
