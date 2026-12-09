/*
 * Runs /run/current-system/sw/bin/restic with this program's arguments and
 * reports the run to healthchecks.io (URL read from $HC_URL_FILE, if set).
 *
 * It exists so Full Disk Access can be granted to one small binary that
 * rarely changes: TCC attributes restic's reads to the launchd job's own
 * program, and restic's store path changes on every bump.
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int run(char *const argv[]) {
  pid_t pid = fork();
  if (pid < 0) return 127;
  if (pid == 0) {
    execv(argv[0], argv);
    perror(argv[0]);
    _exit(127);
  }
  int st;
  while (waitpid(pid, &st, 0) < 0)
    if (errno != EINTR) return 127;
  return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
}

static void ping(const char *url, const char *suffix) {
  if (!url[0]) return;
  char full[1024];
  snprintf(full, sizeof full, "%s/%s", url, suffix);
  char *argv[] = {"/usr/bin/curl", "-fsS", "-m", "15", "--retry", "3",
                  "-o", "/dev/null", full, NULL};
  run(argv);
}

int main(int argc, char **argv) {
  char url[512] = "";
  const char *url_file = getenv("HC_URL_FILE");
  FILE *f = url_file ? fopen(url_file, "r") : NULL;
  if (f) {
    if (!fgets(url, sizeof url, f)) url[0] = '\0';
    fclose(f);
    url[strcspn(url, " \t\r\n")] = '\0';
  } else if (url_file) {
    fprintf(stderr, "healthchecks: %s missing, not pinging\n", url_file);
  }

  char *args[256];
  if (argc > 255) return 2;
  args[0] = "/run/current-system/sw/bin/restic";
  for (int i = 1; i < argc; i++) args[i] = argv[i];
  args[argc] = NULL;

  ping(url, "start");
  int status = run(args);
  char code[16];
  snprintf(code, sizeof code, "%d", status);
  ping(url, code);
  return status;
}
