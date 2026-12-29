// Runs a Futhark program in Futhark's interpreter and connects it to the engine.
//
// Futhark can't write to a file or call C, but the interpreter prints every
// #[trace] to its error output, and its io.loadbytes reads a file. So the
// interpreted interop library traces each call as worlds_call and reads the
// reply from the named pipe replies/<n>, where n counts the calls made so far.
// The line tracer that the build inserts traces worlds_l<line> before each line
// runs, and worlds_v<line>_<name> with each value a line sets.
//
// This relay reads the interpreter's error output, sends calls and events to
// the calls pipe, and writes each reply to its pipe. Every other line of the
// error output, such as the student's own traces and errors, passes through.
//
// Usage: relay <futhark> <main.fut>
// INTEROP_CALLS and INTEROP_REPLIES name the engine's two pipes.

#define _GNU_SOURCE
#define _DARWIN_C_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define LINE_LIMIT 10000
#define VALUE_LIMIT 2000

static FILE *calls;
static FILE *replies;
static pid_t program;
static char directory[PATH_MAX];
static int reply_pipe = -1; // the pipe for the next call, held open read-write
static int call_count;

static bool started;
static int lines_sent;
static bool lines_stopped;

// The record being read: a trace's tag and value, which can go over several lines.
static char *record;
static size_t record_length, record_size;
static bool record_is_ours;

static void append(const char *text, size_t length)
{
   if (record_length + length + 1 > record_size) {
      record_size = (record_length + length + 1) * 2;
      record = realloc(record, record_size);
   }
   memcpy(record + record_length, text, length);
   record_length += length;
   record[record_length] = '\0';
}

// Writes a field with tabs, new lines, carriage returns and backslashes escaped.
static void put_escaped(const char *text)
{
   for (; *text; text++) {
      switch (*text) {
      case '\\': fputs("\\\\", calls); break;
      case '\t': fputs("\\t", calls); break;
      case '\n': fputs("\\n", calls); break;
      case '\r': fputs("\\r", calls); break;
      default: fputc(*text, calls);
      }
   }
}

static void cleanup(void)
{
   char path[PATH_MAX + 32];
   for (int n = call_count; n <= call_count + 1; n++) {
      snprintf(path, sizeof path, "%s/replies/%d", directory, n);
      unlink(path);
   }
   snprintf(path, sizeof path, "%s/replies", directory);
   rmdir(path);
   rmdir(directory);
}

static void stop(int code)
{
   fflush(calls);
   fflush(stderr);
   if (program > 0) {
      kill(program, SIGKILL);
      waitpid(program, NULL, 0);
   }
   cleanup();
   exit(code);
}

// Makes the pipe for call n, and opens it read-write, so it counts as having a
// writer before the program opens it. The interpreter opens files without
// blocking, and a pipe with no writer reads as empty at once.
static void prepare_reply(int n)
{
   char path[PATH_MAX + 32];
   snprintf(path, sizeof path, "%s/replies/%d", directory, n);
   if (mkfifo(path, 0600) != 0 || (reply_pipe = open(path, O_RDWR)) < 0) {
      perror("relay: reply pipe");
      stop(1);
   }
}

// Writes the reply to call n, waits until the program has read all of it,
// and closes the pipe, which ends the program's read.
static void give_reply(const char *reply)
{
   int pipe_for_this_call = reply_pipe;
   prepare_reply(call_count + 1);

   size_t length = strlen(reply);
   if (write(pipe_for_this_call, reply, length) != (ssize_t)length) {
      perror("relay: reply");
      stop(1);
   }
   struct timespec pause = {0, 20000};
   for (;;) {
      int waiting = 0;
      if (ioctl(pipe_for_this_call, FIONREAD, &waiting) != 0 || waiting == 0)
         break;
      if (waitpid(program, NULL, WNOHANG) == program) {
         program = 0;
         break;
      }
      nanosleep(&pause, NULL);
   }
   close(pipe_for_this_call);

   char path[PATH_MAX + 32];
   snprintf(path, sizeof path, "%s/replies/%d", directory, call_count);
   unlink(path);
   call_count++;
}

// Sends a world call and gives the program the reply.
// The program traces the call as an array of bytes, such as [109, 111, 118, 101, 9, 55],
// which spell the name, then a tab and the line, then each argument after a tab.
static void world_call(const char *value)
{
   fflush(calls);
   const char *p = value;
   while (*p) {
      if (*p >= '0' && *p <= '9') {
         long byte = strtol(p, (char **)&p, 10);
         fputc((int)byte, calls);
      } else {
         p++;
      }
   }
   fputc('\n', calls);
   fflush(calls);

   static char *reply;
   static size_t reply_size;
   if (getline(&reply, &reply_size, replies) < 0)
      stop(1);
   reply[strcspn(reply, "\n")] = '\0';

   if (strcmp(reply, "done") == 0)
      stop(0);
   if (strncmp(reply, "ok", 2) != 0 || (reply[2] != '\0' && reply[2] != '\t'))
      stop(1);
   give_reply(reply);
}

static void send_line(long line)
{
   if (!started || lines_stopped)
      return;
   if (lines_sent == LINE_LIMIT) {
      fprintf(calls, "@lines_stopped\t%ld\n", line);
      lines_stopped = true;
      return;
   }
   lines_sent++;
   fprintf(calls, "@line_started\t%ld\n", line);
}

// A value is the world if it is a record of one field named worlds_world.
static void send_variable(long line, const char *name, const char *value)
{
   if (!started || lines_stopped || strncmp(value, "{worlds_world = ", 16) == 0)
      return;
   fprintf(calls, "@variable_changed\t%ld\t", line);
   put_escaped(name);
   fputc('\t', calls);
   if (strlen(value) > VALUE_LIMIT) {
      char shortened[VALUE_LIMIT + 4];
      memcpy(shortened, value, VALUE_LIMIT);
      strcpy(shortened + VALUE_LIMIT, "...");
      put_escaped(shortened);
   } else {
      put_escaped(value);
   }
   fputc('\n', calls);
}

// Handles one of the library's or the tracer's traces, as "tag: value".
static void handle_record(void)
{
   char *colon = strstr(record, ": ");
   if (!colon)
      return;
   *colon = '\0';
   const char *tag = record + strlen("worlds_");
   const char *value = colon + 2;

   if (strcmp(tag, "call") == 0) {
      world_call(value);
   } else if (strcmp(tag, "start") == 0) {
      started = true;
   } else if (tag[0] == 'l' && tag[1] >= '0' && tag[1] <= '9') {
      send_line(strtol(tag + 1, NULL, 10));
   } else if (tag[0] == 'v' && tag[1] >= '0' && tag[1] <= '9') {
      char *name;
      long line = strtol(tag + 1, &name, 10);
      if (*name == '_')
         send_variable(line, name + 1, value);
   }
}

static void finish_record(void)
{
   if (record_length == 0)
      return;
   if (record_is_ours) {
      handle_record();
   } else {
      fputs(record, stderr);
      fputc('\n', stderr);
   }
   record_length = 0;
}

int main(int argc, char **argv)
{
   if (argc != 3) {
      fputs("usage: relay <futhark> <main.fut>\n", stderr);
      return 1;
   }
   const char *calls_path = getenv("INTEROP_CALLS");
   const char *replies_path = getenv("INTEROP_REPLIES");
   if (!calls_path || !replies_path || !(calls = fopen(calls_path, "w")) ||
       !(replies = fopen(replies_path, "r"))) {
      fputs("INTEROP_CALLS and INTEROP_REPLIES must name the two pipes.\n", stderr);
      return 1;
   }

   const char *tmp = getenv("TMPDIR");
   snprintf(directory, sizeof directory, "%s/futhark-relay.XXXXXX", tmp && *tmp ? tmp : "/tmp");
   if (!mkdtemp(directory)) {
      perror("relay: temporary folder");
      return 1;
   }
   char path[PATH_MAX + 32];
   snprintf(path, sizeof path, "%s/replies", directory);
   if (mkdir(path, 0700) != 0) {
      perror("relay: replies folder");
      return 1;
   }

   fputs("program_started\t0\n", calls);
   fflush(calls);
   static char *reply;
   static size_t reply_size;
   if (getline(&reply, &reply_size, replies) < 0)
      stop(1);

   prepare_reply(0);

   int errors[2], input[2];
   if (pipe(errors) != 0 || pipe(input) != 0) {
      perror("relay: pipe");
      stop(1);
   }
   program = fork();
   if (program < 0) {
      perror("relay: fork");
      stop(1);
   }
   if (program == 0) {
      // The program reads the replies by paths relative to its working folder.
      if (chdir(directory) != 0)
         _exit(1);
      dup2(input[0], 0);
      dup2(errors[1], 2);
      int null = open("/dev/null", O_WRONLY);
      dup2(null, 1);
      close(input[0]);
      close(input[1]);
      close(errors[0]);
      close(errors[1]);
      close(reply_pipe);
      execl(argv[1], argv[1], "run", "-w", "-e", "interop_run", argv[2], (char *)NULL);
      perror("relay: futhark");
      _exit(127);
   }
   close(errors[1]);
   close(input[0]);
   // interop_run takes the number of calls made so far.
   if (write(input[1], "0i32\n", 5) != 5)
      stop(1);
   close(input[1]);

   FILE *program_errors = fdopen(errors[0], "r");
   char *line = NULL;
   size_t line_size = 0;
   ssize_t length;
   while ((length = getline(&line, &line_size, program_errors)) >= 0) {
      if (length > 0 && line[length - 1] == '\n')
         line[--length] = '\0';

      // The interpreter indents the lines after the first line of a long value.
      if (record_length > 0 && line[0] == ' ') {
         if (record_is_ours) {
            size_t start = strspn(line, " ");
            append(" ", 1);
            append(line + start, length - start);
         } else {
            append("\n", 1);
            append(line, length);
         }
         continue;
      }
      finish_record();
      record_is_ours = strncmp(line, "worlds_", 7) == 0;
      append(line, length);
   }
   finish_record();
   fflush(calls);

   int status = 0;
   waitpid(program, &status, 0);
   program = 0;
   cleanup();
   fflush(stderr);
   if (WIFEXITED(status))
      return WEXITSTATUS(status);
   return 1;
}
