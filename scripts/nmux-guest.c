// Small Linux helper used in development containers without a Python installation.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#define st_mtim st_mtimespec
#define st_ctim st_ctimespec
#endif

static _Noreturn void fail(const char *what) {
    perror(what);
    exit(1);
}
static const char *home(void) {
    const char *dir = getenv("HOME");
    if (dir && dir[0] == '/')
        return dir;
    struct passwd *user = getpwuid(getuid());
    if (!user || !user->pw_dir || user->pw_dir[0] != '/') {
        fputs("No home directory\n", stderr);
        exit(1);
    }
    return user->pw_dir;
}
static void json(const char *s) {
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (*p == '"' || *p == '\\') {
            putchar('\\');
            putchar(*p);
        } else if (*p < 32)
            printf("\\u%04x", *p);
        else
            putchar(*p);
    }
    putchar('"');
}
static unsigned long long birth(long pid) {
    char path[80], *line = NULL;
    size_t size = 0;
    snprintf(path, sizeof(path), "/proc/%ld/stat", pid);
    FILE *file = fopen(path, "r");
    if (!file)
        return 0;
    unsigned long long start = 0;
    if (getdelim(&line, &size, '\0', file) > 0) {
        char *end = strrchr(line, ')');
        if (end) {
            char *save = NULL, *token = strtok_r(end + 1, " ", &save);
            for (int field = 3; field < 22 && token; field++)
                token = strtok_r(NULL, " ", &save);
            if (token)
                start = strtoull(token, NULL, 10);
        }
    }
    free(line);
    fclose(file);
    return start;
}
static char *record(const char *session) {
    if (strlen(session) != 32 || strspn(session, "abcdef0123456789") != 32)
        exit(2);
    char *dir, *name;
    if (asprintf(&dir, "%s/.nmux-terminal-sessions", home()) < 0)
        fail("memory");
    if (mkdir(dir, 0700) && errno != EEXIST)
        fail("sessions");
    struct stat st;
    if (lstat(dir, &st) || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077)) {
        fputs("Invalid terminal session directory\n", stderr);
        exit(1);
    }
    if (asprintf(&name, "%s/%s", dir, session) < 0)
        fail("memory");
    free(dir);
    return name;
}
static char *cwd_for(const char *session) {
    char *name = record(session), *cwd = NULL, *header = NULL;
    size_t capacity = 0;
    FILE *file = fopen(name, "r");
    free(name);
    if (!file) {
        if (errno == ENOENT)
            return NULL;
        fail("session");
    }
    long pid;
    unsigned long long start;
    if (getline(&header, &capacity, file) > 0 && sscanf(header, "%ld %llu", &pid, &start) == 2 &&
        pid > 0) {
        char path[80], actual[PATH_MAX + 1];
        snprintf(path, sizeof(path), "/proc/%ld/cwd", pid);
        ssize_t n = start && birth(pid) == start ? readlink(path, actual, PATH_MAX) : -1;
        if (n > 0 && n < PATH_MAX && birth(pid) == start) {
            actual[n] = 0;
            cwd = strdup(actual);
        } else {
            capacity = 0;
            if (getdelim(&cwd, &capacity, '\0', file) < 0) {
                free(cwd);
                cwd = NULL;
            }
        }
    }
    free(header);
    fclose(file);
    return cwd;
}
static void enter(const char *session, const char *dir, const char *parent) {
    char *inherited = parent ? cwd_for(parent) : NULL;
    if ((!inherited || chdir(inherited)) && chdir(dir) && chdir(home()) && chdir("/"))
        fail("chdir");
    free(inherited);
    char *name = record(session), *temp, *cwd = getcwd(NULL, 0);
    if (!cwd || asprintf(&temp, "%s.XXXXXX", name) < 0)
        fail("cwd");
    int fd = mkstemp(temp);
    if (fd < 0)
        fail("session");
    FILE *file = fdopen(fd, "w");
    if (!file || fprintf(file, "%ld %llu\n%s", (long)getpid(), birth(getpid()), cwd) < 0 ||
        fclose(file) || rename(temp, name))
        fail("save session");
    struct passwd *user = getpwuid(getuid());
    const char *shells[] = {getenv("SHELL"), user ? user->pw_shell : NULL, "/bin/sh"};
    for (unsigned i = 0; i < 3; i++)
        if (shells[i] && shells[i][0] == '/')
            execl(shells[i], shells[i], "-i", (char *)NULL);
    fail("interactive shell");
}
static void list_dir(const char *path) {
    DIR *d = opendir(path);
    if (!d)
        fail("directory");
    putchar('[');
    int first = 1;
    struct dirent *entry;
    while ((entry = readdir(d))) {
        if (entry->d_name[0] == '.')
            continue;
        struct stat st;
        if (fstatat(dirfd(d), entry->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0 ||
            (!S_ISDIR(st.st_mode) && !S_ISREG(st.st_mode)))
            continue;
        if (!first)
            putchar(',');
        first = 0;
        fputs("{\"name\":", stdout);
        json(entry->d_name);
        printf(",\"directory\":%s}", S_ISDIR(st.st_mode) ? "true" : "false");
    }
    closedir(d);
    puts("]");
}
static void stamps(void) {
    char *path = NULL;
    size_t size = 0;
    int first = 1;
    putchar('[');
    while (getdelim(&path, &size, '\0', stdin) > 0) {
        struct stat s;
        if (!first)
            putchar(',');
        first = 0;
        if (lstat(path, &s) == 0)
            printf("[\"%ju\",\"%jd\",\"%jd.%09ld\",\"%jd.%09ld\"]", (uintmax_t)s.st_ino,
                   (intmax_t)s.st_size, (intmax_t)s.st_mtim.tv_sec, s.st_mtim.tv_nsec,
                   (intmax_t)s.st_ctim.tv_sec, s.st_ctim.tv_nsec);
        else if (errno == ENOENT || errno == ENOTDIR)
            fputs("null", stdout);
        else
            fail("stat");
    }
    if (ferror(stdin))
        fail("paths");
    free(path);
    puts("]");
}
static void contents(const char *path, const char *limit_arg) {
    char *end;
    long long limit = limit_arg ? strtoll(limit_arg, &end, 10) : LLONG_MAX;
    if (limit_arg && (!limit_arg[0] || *end || limit < 0 || limit > INT_MAX))
        exit(2);
    struct stat s;
    if (lstat(path, &s))
        fail("file");
    if (limit_arg && S_ISLNK(s.st_mode)) {
        char target[PATH_MAX];
        ssize_t n = readlink(path, target, sizeof(target));
        if (n < 0)
            fail("readlink");
        fwrite(target, 1, (size_t)n, stdout);
        return;
    }
    if (!S_ISREG(s.st_mode))
        exit(1);
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0 || fstat(fd, &s) || !S_ISREG(s.st_mode))
        fail("open regular file");
    char buf[32768];
    while (limit > 0) {
        ssize_t n = read(fd, buf, (size_t)limit < sizeof(buf) ? (size_t)limit : sizeof(buf));
        if (n < 0)
            fail("read");
        if (n == 0)
            break;
        if (fwrite(buf, 1, (size_t)n, stdout) != (size_t)n)
            fail("stdout");
        limit -= n;
    }
    close(fd);
}
static volatile sig_atomic_t child_group = 0;
static void timeout(int sig) {
    (void)sig;
    if (child_group > 0)
        kill(-(pid_t)child_group, SIGKILL);
}
static int timed(char **args) {
    pid_t pid = fork();
    if (pid < 0)
        fail("fork");
    if (!pid) {
        if (setpgid(0, 0))
            fail("setpgid");
        execvp(args[0], args);
        _exit(127);
    }
    setpgid(pid, pid);
    child_group = pid;
    struct sigaction action = {0};
    action.sa_handler = timeout;
    sigemptyset(&action.sa_mask);
    sigaction(SIGALRM, &action, NULL);
    alarm(40);
    int status;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR)
            fail("waitpid");
    alarm(0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
int main(int argc, char **argv) {
    if (argc < 2)
        return 2;
    if (!strcmp(argv[1], "--meta") && argc == 2) {
        char *p = getcwd(NULL, 0);
        if (!p)
            fail("cwd");
        putchar('[');
        json(p);
        putchar(',');
        json(home());
        puts("]");
        free(p);
    } else if (!strcmp(argv[1], "--cwd") && (argc == 3 || argc == 4)) {
        char *p = cwd_for(argv[2]);
        if (!p && argc != 4)
            return 3;
        json(p ? p : argv[3]);
        putchar('\n');
        free(p);
    } else if (!strcmp(argv[1], "--terminal") && (argc == 5 || argc == 7) &&
               !strcmp(argv[3], "--workdir") && (argc == 5 || !strcmp(argv[5], "--parent"))) {
        enter(argv[2], argv[4], argc == 7 ? argv[6] : NULL);
    } else if (!strcmp(argv[1], "--stamps") && argc == 2)
        stamps();
    else if (!strcmp(argv[1], "--list") && argc == 3)
        list_dir(argv[2]);
    else if (!strcmp(argv[1], "--contents") && argc == 4)
        contents(argv[2], argv[3]);
    else if (!strcmp(argv[1], "--download") && argc == 3)
        contents(argv[2], NULL);
    else if (!strcmp(argv[1], "--timed") && argc >= 3)
        return timed(argv + 2);
    else
        return 2;
    return ferror(stdout) ? 1 : 0;
}
