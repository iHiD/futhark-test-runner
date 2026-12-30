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
// Starting the interpreter takes about 0.25 s on a t3.medium, most of it spent
// checking Futhark's prelude, and a program's run often takes less. So the build
// also starts a server: a relay that runs the program in Futhark's REPL, which
// reads and checks it once, and evaluates interop_run again for each run.
// The server listens on a socket in the build folder. A run that finds it sends
// it the engine's pipes and its own error output, and waits for the exit code.
// A run that finds no server starts the interpreter itself.
//
// Usage: relay <futhark> <main.fut>
// INTEROP_CALLS and INTEROP_REPLIES name the engine's two pipes.
// relay --serve <futhark> <main.fut> starts the server in the background. It exits with 0
// once the REPL has read and checked the program, and with 1 if the server can't serve it.

#define _GNU_SOURCE
#define _DARWIN_C_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define LINE_LIMIT 10000
#define VALUE_LIMIT 2000
#define SERVER_SOCKET "server.sock"

static FILE *calls;
static FILE *replies;
static pid_t program;
static char directory[PATH_MAX];
static int reply_pipe = -1; // the pipe for the next call, held open read-write
static int call_count;

static bool started;
static int lines_sent;
static bool lines_stopped;

// In the server, a run that has to stop interrupts the REPL's evaluation, and the
// server then reads the REPL's output up to the line that marks the end of a run.
static bool serving;
static bool stopping;
static int stop_code;
static bool finished; // main returned
static bool run_ended; // the REPL has finished with this run's commands
static bool evaluating; // the REPL is evaluating a run's commands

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

static void remove_replies(void)
{
   if (reply_pipe >= 0) {
      close(reply_pipe);
      reply_pipe = -1;
   }
   char path[PATH_MAX + 32];
   for (int n = call_count; n <= call_count + 1; n++) {
      snprintf(path, sizeof path, "%s/replies/%d", directory, n);
      unlink(path);
   }
   snprintf(path, sizeof path, "%s/replies", directory);
   rmdir(path);
}

static void cleanup(void)
{
   remove_replies();
   rmdir(directory);
}

static void kill_program(int signal)
{
   if (program > 0)
      kill(program, signal);
}

// The REPL gets two seconds to stop after an interrupt.
static void on_alarm(int signal)
{
   (void)signal;
   kill_program(SIGKILL);
}

static void stop(int code)
{
   if (serving) {
      if (!stopping) {
         stopping = true;
         stop_code = code;
         if (evaluating) {
            kill_program(SIGINT);
            alarm(2);
         }
      }
      return;
   }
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
      reply_pipe = -1;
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
   if (stopping || write(pipe_for_this_call, reply, length) != (ssize_t)length) {
      if (!stopping)
         perror("relay: reply");
      stop(1);
      close(pipe_for_this_call);
      return;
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
   if (getline(&reply, &reply_size, replies) < 0) {
      stop(1);
      return;
   }
   reply[strcspn(reply, "\n")] = '\0';

   if (strcmp(reply, "done") == 0) {
      stop(0);
      return;
   }
   if (strncmp(reply, "ok", 2) != 0 || (reply[2] != '\0' && reply[2] != '\t')) {
      stop(1);
      return;
   }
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

   if (strcmp(tag, "run_ended") == 0) {
      run_ended = true;
   } else if (stopping) {
      return;
   } else if (strcmp(tag, "finished") == 0) {
      finished = true;
   } else if (strcmp(tag, "call") == 0) {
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
   } else if (!stopping) {
      fputs(record, stderr);
      fputc('\n', stderr);
   }
   record_length = 0;
}

static void close_from(int lowest, int keep)
{
   long highest = sysconf(_SC_OPEN_MAX);
   if (highest < 0 || highest > 4096)
      highest = 4096;
   for (int fd = lowest; fd < highest; fd++) {
      if (fd != keep)
         close(fd);
   }
}

// The folder the program runs in, with the folder for the replies' pipes.
static bool make_directory(void)
{
   const char *tmp = getenv("TMPDIR");
   snprintf(directory, sizeof directory, "%s/futhark-relay.XXXXXX", tmp && *tmp ? tmp : "/tmp");
   if (!mkdtemp(directory)) {
      perror("relay: temporary folder");
      return false;
   }
   return true;
}

static bool make_replies_folder(void)
{
   char path[PATH_MAX + 32];
   snprintf(path, sizeof path, "%s/replies", directory);
   if (mkdir(path, 0700) != 0) {
      perror("relay: replies folder");
      return false;
   }
   return true;
}

// Opens a terminal, with the master end in ends[0] and the other end in ends[1].
// The REPL prints its traces on its output, which a Haskell program buffers
// unless it is a terminal. The terminal is raw, so it passes the text unchanged.
static bool open_terminal(int ends[2])
{
   ends[0] = posix_openpt(O_RDWR | O_NOCTTY);
   if (ends[0] < 0 || grantpt(ends[0]) != 0 || unlockpt(ends[0]) != 0)
      return false;
   const char *name = ptsname(ends[0]);
   ends[1] = name ? open(name, O_RDWR | O_NOCTTY) : -1;
   struct termios settings;
   if (ends[1] < 0 || tcgetattr(ends[1], &settings) != 0)
      return false;
   cfmakeraw(&settings);
   return tcsetattr(ends[1], TCSANOW, &settings) == 0;
}

// Starts Futhark with its input and output connected to pipes, in the folder the program runs in.
// For the REPL, its output and error output both go to a terminal.
static FILE *start_futhark(char *const arguments[], int *input, bool output_is_errors)
{
   int output_pipe[2], input_pipe[2];
   if ((output_is_errors ? pipe(output_pipe) != 0 : !open_terminal(output_pipe)) ||
       pipe(input_pipe) != 0) {
      perror("relay: pipe");
      return NULL;
   }
   program = fork();
   if (program < 0) {
      perror("relay: fork");
      return NULL;
   }
   if (program == 0) {
      // The program reads the replies by paths relative to its working folder.
      if (chdir(directory) != 0)
         _exit(1);
      dup2(input_pipe[0], 0);
      int null = open("/dev/null", O_WRONLY);
      dup2(output_is_errors ? null : output_pipe[1], 1);
      dup2(output_pipe[1], 2);
      close_from(3, -1);
      // On a terminal, the REPL prints its banner unless TERM is dumb.
      if (!output_is_errors)
         setenv("TERM", "dumb", 1);
      execv(arguments[0], arguments);
      perror("relay: futhark");
      _exit(127);
   }
   close(output_pipe[1]);
   close(input_pipe[0]);
   *input = input_pipe[1];
   return fdopen(output_pipe[0], "r");
}

// Each line goes to the calls pipe in one write. If the engine stops the run,
// it then writes its own last line, and a part of a line in front of it would hide it.
static bool open_engine_pipes(void)
{
   const char *calls_path = getenv("INTEROP_CALLS");
   const char *replies_path = getenv("INTEROP_REPLIES");
   if (!calls_path || !replies_path || !(calls = fopen(calls_path, "w")))
      return false;
   setvbuf(calls, NULL, _IOLBF, 1 << 16);
   return (replies = fopen(replies_path, "r")) != NULL;
}

static bool send_program_started(void)
{
   fputs("program_started\t0\n", calls);
   fflush(calls);
   static char *reply;
   static size_t reply_size;
   return getline(&reply, &reply_size, replies) >= 0;
}

// On a terminal the REPL colours its prompt, and perhaps its messages, with escape
// sequences such as "\033[0;1m". This removes them, in place.
static void remove_colours(char *text)
{
   char *out = text;
   for (char *in = text; *in;) {
      if (in[0] == '\033' && in[1] == '[') {
         in += 2;
         while ((*in >= '0' && *in <= '9') || *in == ';' || *in == '?')
            in++;
         if (*in)
            in++;
         continue;
      }
      *out++ = *in++;
   }
   *out = '\0';
}

// The REPL starts each line of output after a command with its prompt, such as "[3]> ".
static char *skip_prompts(char *text)
{
   remove_colours(text);
   for (;;) {
      char *p = text;
      if (*p++ != '[')
         return text;
      while (*p >= '0' && *p <= '9')
         p++;
      if (p == text + 1 || strncmp(p, "]> ", 3) != 0)
         return text;
      text = p + 3;
   }
}

// The last frame of a backtrace in the REPL is the command, such as "   #2  [5]> :1:9-30".
static bool is_command_frame(const char *text)
{
   const char *frame = strchr(text, '#');
   const char *place = frame ? strchr(frame, '[') : NULL;
   return place && strspn(text, " ->") == (size_t)(frame - text) && strstr(place, "]> :") != NULL;
}

// Reads the program's output and relays it, until the program ends, or in the
// server until the REPL has finished with the run's commands.
static void relay_output(FILE *output)
{
   static char *line;
   static size_t line_size;
   ssize_t length;
   while (!run_ended && (length = getline(&line, &line_size, output)) >= 0) {
      if (length > 0 && line[length - 1] == '\n')
         line[--length] = '\0';
      char *text = line;
      if (serving) {
         text = skip_prompts(line);
         length = (ssize_t)strlen(text);
         // The REPL prints the value of each command, which is always ().
         if (strcmp(text, "()") == 0) {
            finish_record();
            continue;
         }
         if (is_command_frame(text))
            continue;
         // Before the program starts, the REPL prints only what an interrupt left behind.
         if (!started && strncmp(text, "worlds_", 7) != 0)
            continue;
      }

      // The interpreter indents the lines after the first line of a long value.
      if (record_length > 0 && text[0] == ' ') {
         if (record_is_ours) {
            size_t start = strspn(text, " ");
            append(" ", 1);
            append(text + start, length - start);
         } else {
            append("\n", 1);
            append(text, length);
         }
         continue;
      }
      finish_record();
      record_is_ours = strncmp(text, "worlds_", 7) == 0;
      append(text, length);
   }
   finish_record();
   fflush(calls);
}

static int repl_input = -1;
static FILE *repl_output;

#define RUN_ENDED "#[trace(worlds_run_ended)] ()\n"

// Starts the REPL, and waits until it has read and checked the program.
// Its warnings are left out, as the build has shown them.
// If it prints anything else, such as a trace from a top-level value, the server isn't used,
// because the REPL prints that only once and a run in the interpreter prints it every time.
static bool start_repl(const char *futhark, const char *main_fut)
{
   char *arguments[] = {(char *)futhark, "repl", (char *)main_fut, NULL};
   if (!make_directory() || !(repl_output = start_futhark(arguments, &repl_input, false)))
      return false;
   if (write(repl_input, RUN_ENDED, strlen(RUN_ENDED)) != (ssize_t)strlen(RUN_ENDED))
      return false;
   char *line = NULL;
   size_t line_size = 0;
   ssize_t length;
   while ((length = getline(&line, &line_size, repl_output)) >= 0) {
      if (length > 0 && line[length - 1] == '\n')
         line[--length] = '\0';
      char *text = skip_prompts(line);
      if (strcmp(text, "worlds_run_ended: ()") == 0) {
         length = getline(&line, &line_size, repl_output);
         bool ready = length >= 0 && strncmp(skip_prompts(line), "()", 2) == 0;
         free(line);
         return ready;
      }
      if (strncmp(text, "Warning at ", 11) != 0 && text[0] != ' ' && text[0] != '\0')
         break;
   }
   free(line);
   return false;
}

static pid_t watcher;

// Runs the program once in the REPL, for the run that sent its error output, and
// sends it the exit code. Returns false if the REPL has gone.
static bool serve_run(int connection, int run_errors, const char *calls_path, const char *replies_path)
{
   started = false;
   lines_sent = 0;
   lines_stopped = false;
   call_count = 0;
   record_length = 0;
   stopping = false;
   finished = false;
   run_ended = false;

   // A run that gets no 'A' runs the program itself.
   if (waitpid(program, NULL, WNOHANG) != 0 || write(connection, "A", 1) != 1) {
      close(run_errors);
      return waitpid(program, NULL, WNOHANG) == 0;
   }
   dup2(run_errors, 2);
   close(run_errors);

   // If the run ends first, because the engine stopped it, the watcher interrupts the program.
   watcher = fork();
   if (watcher == 0) {
      close_from(0, connection);
      char byte;
      while (read(connection, &byte, 1) < 0 && errno == EINTR)
         ;
      kill_program(SIGINT);
      sleep(2);
      kill_program(SIGKILL);
      _exit(0);
   }

   int code = 1;
   bool alive = true;
   setenv("INTEROP_CALLS", calls_path, 1);
   setenv("INTEROP_REPLIES", replies_path, 1);
   if (open_engine_pipes() && send_program_started() && make_replies_folder()) {
      prepare_reply(0);
      if (!stopping) {
         static const char command[] =
            "let _ = interop_run 0i32 in #[trace(worlds_finished)] ()\n" RUN_ENDED;
         evaluating = true;
         if (write(repl_input, command, strlen(command)) == (ssize_t)strlen(command))
            relay_output(repl_output);
         evaluating = false;
         alarm(0);
         alive = run_ended;
         code = stopping ? stop_code : finished ? 0 : 1;
      }
   }

   kill(watcher, SIGKILL);
   waitpid(watcher, NULL, 0);
   remove_replies();
   if (calls)
      fclose(calls);
   if (replies)
      fclose(replies);
   calls = replies = NULL;
   fflush(stderr);
   int null = open("/dev/null", O_WRONLY);
   dup2(null, 2);
   close(null);
   unsigned char byte = (unsigned char)code;
   if (write(connection, &byte, 1) != 1) {
      // The run has gone, and nobody reads the code.
   }
   return alive;
}

// True while the server's socket is still the one it made. A new build of the
// folder removes it, and then this server has nothing more to do.
static bool socket_is_ours(const struct stat *made)
{
   struct stat now;
   return stat(SERVER_SOCKET, &now) == 0 && now.st_ino == made->st_ino && now.st_dev == made->st_dev;
}

// ready is a pipe to the build, which gets one byte once the REPL has the program.
_Noreturn static void serve(const char *futhark, const char *main_fut, int ready)
{
   signal(SIGPIPE, SIG_IGN);
   signal(SIGALRM, on_alarm);
   serving = true;

   int listener = socket(AF_UNIX, SOCK_STREAM, 0);
   struct sockaddr_un address = {.sun_family = AF_UNIX};
   strcpy(address.sun_path, SERVER_SOCKET);
   // If a server is already listening, this one isn't needed.
   if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof address) != 0)
      _exit(0);
   struct stat made;
   if (stat(SERVER_SOCKET, &made) == 0 && listen(listener, 8) == 0 &&
       start_repl(futhark, main_fut)) {
      if (write(ready, "R", 1) != 1)
         kill_program(SIGKILL);
      close(ready);
      for (;;) {
         struct pollfd waiting = {.fd = listener, .events = POLLIN};
         int polled = poll(&waiting, 1, 1000);
         if (polled == 0 || (polled < 0 && errno == EINTR)) {
            if (socket_is_ours(&made))
               continue;
            break;
         }
         int connection = accept(listener, NULL, NULL);
         if (connection < 0) {
            if (errno == EINTR)
               continue;
            break;
         }
         // The run sends the paths of the engine's two pipes, and its error output.
         char paths[2 * PATH_MAX + 2] = {0};
         struct iovec data = {.iov_base = paths, .iov_len = sizeof paths - 1};
         union {
            struct cmsghdr header;
            char space[CMSG_SPACE(sizeof(int))];
         } control;
         struct msghdr message = {.msg_iov = &data, .msg_iovlen = 1,
                                  .msg_control = &control, .msg_controllen = sizeof control};
         ssize_t received = recvmsg(connection, &message, 0);
         struct cmsghdr *header = CMSG_FIRSTHDR(&message);
         bool alive = true;
         if (received > 0 && header && header->cmsg_type == SCM_RIGHTS) {
            int run_errors;
            memcpy(&run_errors, CMSG_DATA(header), sizeof run_errors);
            alive = serve_run(connection, run_errors, paths, paths + strlen(paths) + 1);
         }
         close(connection);
         if (!alive)
            break;
      }
   }
   if (socket_is_ours(&made))
      unlink(SERVER_SOCKET);
   kill_program(SIGKILL);
   cleanup();
   _exit(0);
}

// Starts the server in the background, in its own session, so the engine
// doesn't stop it with the build. Returns true once the REPL has the program.
static bool start_server(const char *futhark, const char *main_fut)
{
   int ready[2];
   if (pipe(ready) != 0)
      return false;
   pid_t child = fork();
   if (child != 0) {
      close(ready[1]);
      if (child > 0)
         waitpid(child, NULL, 0);
      char byte;
      ssize_t got;
      do
         got = read(ready[0], &byte, 1);
      while (got < 0 && errno == EINTR);
      return got == 1;
   }
   setsid();
   if (fork() != 0)
      _exit(0);
   int null = open("/dev/null", O_RDWR);
   dup2(null, 0);
   dup2(null, 1);
   dup2(null, 2);
   close_from(3, ready[1]);
   serve(futhark, main_fut, ready[1]);
}

// Hands the run to the server, if there is one, and then exits with the program's exit code.
static void run_in_server(void)
{
   struct sockaddr_un address = {.sun_family = AF_UNIX};
   strcpy(address.sun_path, SERVER_SOCKET);
   int connection = socket(AF_UNIX, SOCK_STREAM, 0);
   if (connection < 0)
      return;
   if (connect(connection, (struct sockaddr *)&address, sizeof address) != 0) {
      close(connection);
      return;
   }

   char paths[2 * PATH_MAX + 2];
   int size = snprintf(paths, sizeof paths, "%s%c%s", getenv("INTEROP_CALLS"), '\0',
                       getenv("INTEROP_REPLIES"));
   struct iovec data = {.iov_base = paths, .iov_len = (size_t)size + 1};
   union {
      struct cmsghdr header;
      char space[CMSG_SPACE(sizeof(int))];
   } control;
   memset(&control, 0, sizeof control);
   struct msghdr message = {.msg_iov = &data, .msg_iovlen = 1, .msg_control = &control,
                            .msg_controllen = sizeof control};
   struct cmsghdr *header = CMSG_FIRSTHDR(&message);
   header->cmsg_level = SOL_SOCKET;
   header->cmsg_type = SCM_RIGHTS;
   header->cmsg_len = CMSG_LEN(sizeof(int));
   int run_errors = 2;
   memcpy(CMSG_DATA(header), &run_errors, sizeof run_errors);

   unsigned char reply;
   if (sendmsg(connection, &message, 0) < 0 || read(connection, &reply, 1) != 1 || reply != 'A') {
      close(connection);
      return;
   }
   ssize_t got;
   do
      got = read(connection, &reply, 1);
   while (got < 0 && errno == EINTR);
   if (got != 1) {
      fputs("relay: the program stopped without an exit code\n", stderr);
      exit(1);
   }
   exit(reply);
}

int main(int argc, char **argv)
{
   bool server = argc == 4 && strcmp(argv[1], "--serve") == 0;
   if (argc != 3 && !server) {
      fputs("usage: relay [--serve] <futhark> <main.fut>\n", stderr);
      return 1;
   }
   const char *futhark = argv[argc - 2];
   const char *main_fut = argv[argc - 1];

   // The server's socket is in the build folder, by a short relative path,
   // because a socket's path can't be longer than about 100 bytes.
   char folder[PATH_MAX];
   snprintf(folder, sizeof folder, "%s", main_fut);
   char *slash = strrchr(folder, '/');
   if (slash) {
      *slash = '\0';
      if (chdir(*folder ? folder : "/") != 0) {
         perror("relay: build folder");
         return 1;
      }
   }

   if (server)
      return start_server(futhark, main_fut) ? 0 : 1;

   if (!getenv("INTEROP_CALLS") || !getenv("INTEROP_REPLIES")) {
      fputs("INTEROP_CALLS and INTEROP_REPLIES must name the two pipes.\n", stderr);
      return 1;
   }
   run_in_server();

   // With no server, this run starts the interpreter itself.
   if (!open_engine_pipes()) {
      fputs("INTEROP_CALLS and INTEROP_REPLIES must name the two pipes.\n", stderr);
      return 1;
   }
   if (!send_program_started())
      stop(1);
   if (!make_directory() || !make_replies_folder())
      return 1;
   prepare_reply(0);

   char *arguments[] = {(char *)futhark, "run", "-w", "-e", "interop_run", (char *)main_fut, NULL};
   int input;
   FILE *output = start_futhark(arguments, &input, true);
   if (!output)
      stop(1);
   // interop_run takes the number of calls made so far.
   if (write(input, "0i32\n", 5) != 5)
      stop(1);
   close(input);
   relay_output(output);

   int status = 0;
   waitpid(program, &status, 0);
   program = 0;
   cleanup();
   fflush(stderr);
   if (WIFEXITED(status))
      return WEXITSTATUS(status);
   return 1;
}
