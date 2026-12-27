// The host of a Futhark program, and the C side of interop.fut.
// Futhark compiles main.fut to a C library, and this file is the program around it.

#define _POSIX_C_SOURCE 200809L

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "main.h"

static FILE *calls;
static FILE *replies;
static char *reply;
static size_t reply_size;

// A string that came back from a call, kept under the number of the world that the call made.
struct text {
   int32_t world;
   char *value;
   struct text *next;
};
static struct text *texts;

static void stop(int code)
{
   fflush(stdout);
   fflush(stderr);
   exit(code);
}

// Sends one line and returns the value of the reply. reply holds its first word.
static const char *send_call(const char *name, int64_t name_length, int64_t line,
                             const char *arguments, int64_t arguments_length)
{
   fprintf(calls, "%.*s\t%lld%.*s\n", (int)name_length, name, (long long)line,
           (int)arguments_length, arguments);
   fflush(calls);

   if (getline(&reply, &reply_size, replies) < 0)
      return NULL;
   reply[strcspn(reply, "\n")] = '\0';

   char *value = strchr(reply, '\t');
   if (value)
      *value++ = '\0';
   return value ? value : "";
}

// host.sh puts a call to this in the place of the body of interop_call in the C that Futhark generates.
// It stops the program if the engine replies with an error, or says the scenario is complete.
// The value is a number, 1 or 0 for a boolean, and the length of the reply if is_text is set.
int interop_call(const unsigned char *name, int64_t name_length, const unsigned char *arguments,
                 int64_t arguments_length, int32_t world, int64_t line, bool is_text,
                 int32_t *next_world, int64_t *value)
{
   const char *replied = send_call((const char *)name, name_length, line, (const char *)arguments,
                                   arguments_length);

   if (replied && strcmp(reply, "done") == 0)
      stop(0);
   if (!replied || strcmp(reply, "ok") != 0)
      stop(1);

   *next_world = world + 1;
   if (is_text) {
      struct text *text = malloc(sizeof *text);
      text->world = *next_world;
      text->value = strdup(replied);
      text->next = texts;
      texts = text;
      *value = (int64_t)strlen(replied);
   } else if (strcmp(replied, "true") == 0 || strcmp(replied, "false") == 0) {
      *value = replied[0] == 't';
   } else {
      *value = strtoll(replied, NULL, 10);
   }
   return 0;
}

// host.sh does the same for interop_reply_byte.
int interop_reply_byte(int32_t world, int64_t index, int8_t *byte)
{
   *byte = 0;
   for (struct text *text = texts; text; text = text->next) {
      if (text->world == world) {
         *byte = (int8_t)text->value[index];
         break;
      }
   }
   return 0;
}

int main(void)
{
   const char *calls_path = getenv("INTEROP_CALLS");
   const char *replies_path = getenv("INTEROP_REPLIES");

   if (!calls_path || !replies_path || !(calls = fopen(calls_path, "w")) ||
       !(replies = fopen(replies_path, "r"))) {
      fputs("INTEROP_CALLS and INTEROP_REPLIES must name the two pipes.\n", stderr);
      return 1;
   }
   send_call("program_started", 15, 0, "", 0);

   struct futhark_context_config *config = futhark_context_config_new();
   struct futhark_context *context = futhark_context_new(config);
   int32_t world;

   // preprocess.sh adds this entry point to the copy of main.fut that is compiled.
   // It gives the program's main the first world.
   if (futhark_entry_interop_run(context, &world, 0) != 0) {
      char *error = futhark_context_get_error(context);
      fputs(error ? error : "The program failed.\n", stderr);
      stop(1);
   }
   stop(0);
}
