/* The library's C ABI, from a plain C program: no SQLite, no Python —
** just a host that can dlopen the file and call it.
**
**   cc -o /tmp/abi_smoke tests/abi_smoke.c -L. -lspinip   (or the .so path)
*/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct spinip_ctx spinip_ctx;

extern spinip_ctx *spinip_ctx_new(void);
extern void spinip_ctx_free(spinip_ctx *ctx);
extern int spinip_run(spinip_ctx *ctx, const char *const *argv, int argc, char **out, size_t *out_len);
extern int spinip_rank(spinip_ctx *ctx, const char *host, char **out, size_t *out_len);
extern int spinip_pins(spinip_ctx *ctx, char **out, size_t *out_len);
extern const char *spinip_version(void);
extern void spinip_free(void *p, size_t len);
extern const char *spinip_last_error(spinip_ctx *ctx);

static int failures = 0;

static void check(int ok, const char *what) {
  printf("%s %s\n", ok ? "ok  " : "FAIL", what);
  if (!ok) failures++;
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  spinip_ctx *ctx = spinip_ctx_new();
  check(ctx != NULL, "the library hands out a context");
  if (!ctx) return 1;

  check(strstr(spinip_version(), "spinip") != NULL, "the library reports its version");

  /* A command, in-process: the same one the binary runs. */
  const char *argv[] = {"info", "--json"};
  char *out = NULL;
  size_t len = 0;
  int rc = spinip_run(ctx, argv, 2, &out, &len);
  check(rc == 0, "spinip_run(info --json) succeeds");
  check(len > 0 && out != NULL, "it produced output");
  printf("     out=%p len=%zu &out=%p &len=%p\n", (void *)out, len, (void *)&out, (void *)&len);
  check(out && strstr(out, "\"kind\"") != NULL, "the output is the CLI's JSON");
  spinip_free(out, len);

  /* The pins table. */
  rc = spinip_pins(ctx, &out, &len);
  check(rc == 0, "spinip_pins succeeds");
  check(out && (strstr(out, "\"kind\"") != NULL), "the pins come back as JSON");
  spinip_free(out, len);

  /* A real measurement — the slow one, and the reason the library exists. */
  rc = spinip_rank(ctx, "cdn.jsdelivr.net", &out, &len);
  check(rc == 0, "spinip_rank measures a domain");
  check(out && strstr(out, "\"rows\"") != NULL, "the ranking carries rows");
  if (rc != 0) printf("     error: %s\n", spinip_last_error(ctx));
  spinip_free(out, len);

  spinip_ctx_free(ctx);
  printf("%s\n", failures ? "FAILED" : "passed");
  return failures ? 1 : 0;
}
