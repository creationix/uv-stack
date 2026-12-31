// measure N INPUT COMMAND [ARG...]: run COMMAND N times, reading INPUT ("-" for none) and writing to
// /dev/null; print the median time in milliseconds and the peak memory in MB. It is small itself,
// because Linux counts what a process used before it became COMMAND.
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int compare(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return (x > y) - (x < y);
}
static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

int main(int argc, char **argv) {
  if (argc < 4) return 2;
  int n = atoi(argv[1]);
  double *took = malloc(n * sizeof *took);
  long peak = 0;
  for (int i = 0; i < n; i++) {
    double start = now();
    pid_t child = fork();
    if (child == 0) {
      dup2(open(strcmp(argv[2], "-") ? argv[2] : "/dev/null", O_RDONLY), 0);
      dup2(open("/dev/null", O_WRONLY), 1);
      execvp(argv[3], argv + 3);
      _exit(127);
    }
    int status;
    struct rusage used;
    wait4(child, &status, 0, &used);
    took[i] = now() - start;
    if (status != 0) {
      fprintf(stderr, "%s failed\n", argv[3]);
      return 1;
    }
    if (used.ru_maxrss > peak) peak = used.ru_maxrss;
  }
  qsort(took, n, sizeof *took, compare);
  printf("%.2f %.1f\n", took[n / 2], peak / 1024.0);
}
