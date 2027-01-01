#! /usr/bin/env pike

// Xenofarm result parser
// By Martin Nilsson

#if !constant(zero)
typedef int(0..0) zero;
#endif

#pragma no_deprecation_warnings

string sqlurl;

Sql.Sql xfdb;
int result_poll = 60;
string project;
string remote;
string branch;
string result_dir;
string work_dir;
string web_dir;
string web_format;
bool multi_project = false;

string build_id_file = "buildid.txt";
string machine_id_file = "machineid.txt";
string main_log_file = "mainlog.txt";
string compilation_step_name = "build/compile";
string compilation_log_file = "compilelog.txt";
string post_script;

int(0..1) verbose;
int(0..1) dry_run;

// How many hours a package set aside by recover() is kept in the result
// dir for debugging before it's removed (--keep-failed); 0 keeps them.
int keep_failed = 32;

// The prefixes recover() sets packages aside with.
constant failed_prefixes = ({ "nobuild", "nosys", "dup", "unpack", "bad",
				"crash" });
int(0..1) keep_going = 1;

// Result packages that we have already tried to process, but could
// not, due to some error.  Those files will be skipped in the
// future (until the result parser is restarted).
multiset(string) processed_results = (<>);
array(string) ignored_warnings = ({});

class Stack {
  inherit ADT.Stack;
#if _MINOR_<3
  protected int _sizeof() { return ptr; }
  protected array _values() { return values(arr[..ptr-1]); }
#endif
}

//
// Helper functions
//

void debug(string msg, mixed ... args) {
  if(verbose)
    write("[" + Calendar.ISO.now()->format_tod() + "] "+msg, @args);
}

// The longest line the parser reads from a package's files; the rest of
// a longer line is left out. Packages come from anywhere, and a line is
// read into memory whole.
int max_line = 65536;

//! Reads the lines of an open file, each cut to @[max_line] bytes, so
//! that a package's files are read with bounded memory.
class LineReader
{
  protected Stdio.File f;
  protected int(0..1) trim;
  protected string buf = "";
  protected array(string) lines = ({});
  protected int pos, eof, skipping;

  //! With @[trim], carriage returns at the ends of lines are removed.
  protected void create(Stdio.File f, int(0..1)|void trim)
  {
    this::f = f;
    this::trim = trim;
  }

  //! Returns the next line, without its newline, or 0 at the end.
  string|zero next_line()
  {
    while(pos >= sizeof(lines)) {
      if(eof)
	return 0;
      lines = ({});
      pos = 0;
      string data = f->read(65536);
      if(!data || !sizeof(data)) {
	eof = 1;
	if(sizeof(buf) && !skipping)
	  lines = ({ buf });
	buf = "";
	continue;
      }
      array(string) parts = (buf + data) / "\n";
      buf = parts[-1];
      parts = parts[..<1];
      // The rest of a line that was too long.
      if(skipping && sizeof(parts)) {
	parts = parts[1..];
	skipping = 0;
      }
      if(sizeof(buf) > max_line) {
	if(!skipping)
	  parts += ({ buf });
	skipping = 1;
	buf = "";
      }
      lines = map(parts, lambda(string l) {
			   l = l[..max_line-1];
			   if(trim && has_suffix(l, "\r"))
			     l = l[..<1];
			   return l;
			 });
    }
    return lines[pos++];
  }
}

// At most the first max_line bytes of the file fn, or 0.
string|zero read_start(string fn)
{
  Stdio.File f = Stdio.File();
  if(!f->open(fn, "r"))
    return 0;
  string data = f->read(max_line);
  f->close();
  return data;
}

Sql.Sql get_db()
{
  if (!sqlurl || (xfdb && (xfdb->ping() >= 0))) {
    return xfdb;
  }
  return xfdb = Sql.Sql(sqlurl);
}

array persistent_query( string q, mixed ... args ) {
  int(0..) try;
  mixed err;
  array res;
  do {
    try++;
    Sql.Sql db = get_db();
    err = catch {
	res = db->query(q, @args);
      };
    if(err) {
      switch(try) {
      case 1:
	write("Database query %s failed. Continue to try...\n",
	      sprintf(q, @Array.map(args, lambda (mixed x) {
					    if (intp(x))
					      return x;
					    else if (stringp(x))
					      return "'" + db->quote(x) + "'";
					    else
					      return "'" + db->quote(sprintf("%O", x)) + "'";
					  }) ));
	if(arrayp(err) && sizeof(err) && stringp(err[0]))
	  debug("(%s)\n", err[0..sizeof(err)-2] * ":");
	break;
      case 2..5:
	sleep(1);
	break;
      default:
	sleep(60);
	if(!try%10) debug("Continue to try... (try %d)\n", try);
      }
    }
  } while(err);
  return res;
}


//
// "API" functions
//

//! Reads the contents of the build id file @[fn] and adds the number
//! on the first line of the file to the @[res] mapping under the key
//! "build". The value will be casted to an int.
void parse_build_id(string fn, mapping res) {
  string file = read_start(fn);
  if(!file || !sizeof(file)) {
    werror("Failed to read buildid.\n");
    return;
  }
  file = String.trim_all_whites( (file/"\n")[0] );
  if(!file) return;
  res->build = (int)file;
}

//! Reads the contents of the machine id file @[fn] and adds the key-
//! value pairs in it with the keys in @[machine_id_keys] to the @[res]
//! mapping. If several pairs with the same key is defined in the file,
//! the last one is added.
//!
//! If the @[res] mapping contains the keys sysname, release, machine and
//! not the key platform, after importing all keys from the machine id file,
//! a key platform will be added containing the expected output from
//! "uname -s -r -m" concatenated with the test name, unless the test name
//! is "default".
void parse_machine_id(string fn, mapping res)
{
  Stdio.File f = Stdio.File();
  if (!f->open(fn, "r")) return;

  // Only these keys, which describe the client: the file comes from the
  // client, and res also holds what the parser found (build, status,
  // tasks), which the file mustn't set.
  LineReader lines = LineReader(f, 1);
  while(string pair = lines->next_line()) {
    string|zero key = 0;
    string|zero value = 0;
    sscanf(pair, "%s: %s", key, value);
    if(key && value && machine_id_keys[key])
      res[key] = String.trim_all_whites(value)[..254];
  }
  f->close();

  if(res->sysname=="AIX" && res->version && res->release)
    res->release = res->version + "." + res->release;

  if(res->sysname && res->release && res->machine && !res->platform) {
    res->platform = res->sysname + " " + res->release + " " + res->machine;
    if(res->testname && res->testname!="default")
      res->platform += " " + res->testname;
  }
}

//! The keys @[parse_machine_id] takes from the machine id file.
constant machine_id_keys = (< "nodename", "sysname", "release", "version",
                              "machine", "testname", "platform" >);

//! Reads the contents of the main log at @[fn] and adds all the found
//! tasks in the array tasks in @[res]. The array has the following
//! layout;
//!
//! @array
//!   @elem string 0
//!     The name of the task. The task name will be composed as a
//!     string, e.g. if a task configure is performed inside the task
//!     build it will be represented as @tt{"build/configure"@}.
//!   @elem string 0
//!     Contains the status of the task. One of @tt{"FAIL"@},
//!     @tt{"WARN"@} or @tt{"PASS"@}.
//!   @elem int 1
//!     The time the task took, in seconds.
//!   @elem int 2
//!     The number of warnings generated.
//! @endarray
//!
//! @tt{"status"@} in @[res] will be set to the overall status of the
//! build, one of @tt{"FAIL"@}, @tt{"WARN"@} or @tt{"PASS"@}. If the
//! task @tt{"build"@} fails the status will be @tt{"FAIL"@}. If there
//! is any warnings or failures in any of the build tasks the status
//! will be @tt{"WARN"@}. Otherwise it will be @tt{"PASS"@}.
//!
//! @tt{"total_time"@} in @[res] will be set to the time it took to
//! complete all tasks, calculated as the sum of the time it took for
//! all the top level tasks to complete.
void parse_log(string fn, mapping res)
{
  res->status = "FAIL";
  res->tasks=({});

  Stdio.File f = Stdio.File();

  if (!f->open(fn, "r")) return;

  multiset done_tasks = (<>);

  Stack begin = Stack();
  Stack tasks = Stack();

  int push_next;
  string pending_pop;
  LineReader lines = LineReader(f, 1);
  for(int pos = 0; string line = lines->next_line(); pos++) {
    if (!pos) {
      if (line != "FORMAT 2") {
	debug("Log format not \"FORMAT 2\" (%O).\n", line);
	return;
      }
      continue;
    } else if (push_next) {
      begin->push(line);
      push_next = 0;
      continue;
    } else if (pending_pop) {
      int warnings;
      sscanf(pending_pop, "%s %d", pending_pop, warnings);

      string begun = begin->pop();
      int time;
      // dwim_time() takes long on long strings; times are short.
      if(sizeof(line) > 64 || sizeof(begun) > 64 ||
	 catch(time = Calendar.ISO.dwim_time(line)->unix_time()
	       - Calendar.ISO.dwim_time(begun)->unix_time())
      || time < 0)
        {
	  debug("Error parsing time (%O %O).\n", begun, line);
	  time = 0;
        }

      string task = values(tasks)*"/";
      tasks->pop();

      if(done_tasks[task]) {
	debug("Task %O present twice.\n", task);
	pending_pop = 0;
	continue;
      }

      done_tasks[ task ] = 1;
      res->tasks += ({ ({ task, pending_pop, time, warnings }) });
      pending_pop = 0;
      continue;
    } else {
      if(line=="END") break;

      if(has_prefix(line, "BEGIN")) {
        string task;
        sscanf(line, "BEGIN %s", task);
        if(!task || !sizeof(task)) {
	  debug("Empty/missing task name in main log.\n");
	  return;
        }
        if(has_value(task, "/")) {
	  debug("Task contains forbidden character '/'.\n");
	  return;
        }
	// Task names become rows and columns for every result shown, so
	// only short, plain ones, not nested too deep, and not too many.
	string plain;
	sscanf(task, "%[-A-Za-z0-9_.+]", plain);
	if(plain != task || sizeof(task) > 64) {
	  debug("Task name %O not allowed.\n", task);
	  return;
	}
	if(sizeof(tasks) >= max_task_depth ||
	   sizeof(res->tasks) + sizeof(tasks) >= max_tasks) {
	  debug("Too many tasks, or nested too deep.\n");
	  return;
	}
        tasks->push(task);
	push_next = 1;
        continue;
      }

      if(line=="PASS" || line=="FAIL" || has_prefix(line, "WARN")) {
	pending_pop = line;
	continue;
      }
      debug("Error in main log: %O.\n", line);
      break;
    }
  }
  f->close();

  while(sizeof(tasks)) {
    string task = values(tasks)*"/";
    tasks->pop();
    if(done_tasks[task]) {
      debug("Task %O present twice.\n", task);
      continue;
    }
    done_tasks[ task ] = 1;
    res->tasks += ({ ({ task, "FAIL", 0, 0 }) });
  }

  int total_time, badness;
  foreach(res->tasks, [string task, string status, int time, int warnings])
  {
    if(!has_value(task, "/"))
      total_time += time;
    if(status=="WARN" || status=="FAIL")
      badness = 1;
  }
  res->total_time = total_time;
  foreach(res->tasks, [string task, string status, int time, int warnings])
    if(task=="build" && status!="FAIL")
      res->status = badness ? "WARN" : "PASS";
}

// The most tasks a main log may have, and how deep they may nest.
int max_tasks = 500;
int max_task_depth = 8;

void low_count_compilation_warnings(array x)
{
  if(x[0]==compilation_step_name)
    x[3] = count_warnings(compilation_log_file);
}

void count_compilation_warnings(mapping result)
{
  foreach(result->tasks, array x) {
    low_count_compilation_warnings(x);
  }
}

//! Reads the file @[fn] and counts how many warnings it contains. A
//! warning is a line that contains the string "warning" or "(w)" (in
//! any case) and does not match any of the globs listed in the array
//! ignored_warnings.
int count_warnings(string fn)
{
  Stdio.File f = Stdio.File();

  if (!f->open(fn, "r")) return 0;

  int warnings;

  LineReader lines = LineReader(f);
 newline:
  while(string line = lines->next_line()) {
    line = lower_case(line);
    if( has_value(line, "warning")||has_value(line, "(w)") ) {
      foreach(ignored_warnings, string ignore)
        if(glob(ignore,line))
          continue newline;
      warnings++;
    }
  }
  f->close();
  return warnings;
}

//! Calculates the sorting order of a new task.
class TaskOrderGenie {

  protected mapping state = ([]);

  //! Every already done @[task] is fed into this method to update the
  //! genie state.
  void done(array(string)|string task) {
    if(stringp(task)) task=task/"/";
    mapping state = state;
    foreach(task, string part) {
      if(!state[part])
	state[part] = ([]);
      state = state[part];
    }
  }

  //! Gives the correct(?) sorting order of a new task in context of
  //! the already completed tasks. This method might renumber some
  //! tasks in the task table in order to sqeeze in a task between two
  //! tasks.
  int(1..) get_order(array(string) task, int(0..) parent) {
    mapping state = state;
    foreach(task[..sizeof(task)-2], string part) {
      if(!state[part]) {
	// It could be that the state is out of sync with reality, but
	// in the current code we also get here when we are traversing
	// a path, eg. when "build/compile" is added (and the state is
	// empty) we will get state["build"] which is 0.
	state = ([]);
	continue;
      }

      state = state[part];
    }
    if(state[task[-1]])
      error("Task is already stored.\n%O\n%O\n", state, task);

    Sql.Sql db = get_db();

    array res = db->query("SELECT name,sort_order FROM task\n"
			  "WHERE project = %s AND parent=%d",
			  project, parent);

    if(!sizeof(res))
      return 1;

    if(sizeof(res)==sizeof(state))
      return max( @(array(int))res->sort_order )+1;

    res = filter(res, lambda(mapping in) { return state[in->name]; });
    int order = max( 0, @(array(int))res->sort_order );
    db->query("UPDATE task SET sort_order=sort_order+1\n"
	      "WHERE project = %s AND parent=%d AND sort_order>%d",
	      project, parent, order);
    return order+1;
  }
}

//! Returns the id of the task @[tasks], which may be either a string
//! with the "path" to the task with slashes as delimiters, eg. 
//! @tt{build/compile/stage1@}, or an array with the path, eg. @tt{({
//! "build", "compile", "stage1" })@}. If the task is not already in
//! the task table in the database it will be created.
int get_task_id(array(string)|string tasks, TaskOrderGenie gen) {
  if(stringp(tasks)) tasks /= "/";

  int parent;
  if(sizeof(tasks)>1)
    parent = get_task_id( tasks[..sizeof(tasks)-2], gen );
  string task = tasks[-1];

  Sql.Sql db = get_db();

  array res = db->query("SELECT id FROM task\n"
			"WHERE project = %s AND name=%s AND parent=%d",
			project, task, parent);

  if(sizeof(res)) return (int)res[0]->id;

  db->query("INSERT INTO task\n"
	    "SET sort_order = %d, project = %s, parent = %d, name = %s",
	    gen->get_order(tasks, parent), project, parent, task);

  return (int)db->query("SELECT LAST_INSERT_ID() AS id")[0]->id;
}

void find_system(mapping res)
{
  if(!res->nodename)
    return;
  string testname = res->testname;
  if(testname=="default") testname="";

  array qres = persistent_query("SELECT id FROM system WHERE name=%s && "
				"sysname=%s && `release`=%s && version=%s "
				"&& machine=%s && testname=%s",
				res->nodename, res->sysname||"",
				res->release||"", res->version||"",
				res->machine||"", testname);

  if(sizeof(qres))
    res->system = (int)qres[0]->id;
  else {
    Sql.Sql db = get_db();

    db->query("INSERT INTO system (name, sysname, `release`, version, "
	      "machine, testname) VALUES (%s,%s,%s,%s,%s,%s)",
	      res->nodename, res->sysname||"", res->release||"",
	      res->version||"", res->machine||"", testname);
    res->system = (int)db->query("SELECT LAST_INSERT_ID() AS id")[0]->id;
  }
}

// res->nodename must have a value.
// res->tasks must have a value (at least an empty array).
// res->tesname must have a value.
void store_result(mapping res)
{
  if(!res->tasks) return;
  TaskOrderGenie g = TaskOrderGenie();
  Sql.Sql db = get_db();
  foreach(res->tasks, [string task, string status, int time, int warnings]) {
    int task_id = get_task_id(task, g);
    db->query("REPLACE INTO task_result "
	      "(build, system, task, status, warnings, time_spent) "
	      "VALUES (%d, %d, %d, %s, %d, %d)",
	      res->build, res->system, task_id,
	      status, warnings, time );
    g->done(task);
  }
}

// Derived server scripts can override this to support more format
// codes in the --web-format pattern.  The return value should be a
// mapping from format code (such as "%x") to the string that should
// be replaced.
mapping(string:string) extra_web_formats()
{
  return ([ ]);
}

string expand_web_format()
{
  return replace(web_format,
		 ([ "%P": project,
		    "%R": remote,
		    "%B": branch ]) + extra_web_formats());
}

// When result_parser.pike is set up to handle results from more than
// one project (or branch), this function is called when a result
// package has been unpacked.  It should identify the project (and
// branch) and set up project, web_dir (if used), and possibly other
// global variables so that the rest of result_parser.pike can process
// the package properly.
//
// In normal use, everything is set up when the result_parser starts,
// so there is nothing to do.  Derived result_parser can override
// this.
bool configure_project(int buildid)
{
  if(multi_project) {
    Sql.Sql db = get_db();
    array(mapping) rows = db->query(
      "SELECT project, remote, branch\n"
      "FROM build\n"
      "WHERE id = %d", buildid);
    if( sizeof(rows) < 1 )
      return false;
    mapping row = rows[0];
    project = row->project;
    remote = row->remote;
    branch = row->branch;
  }

  if (web_format) {
    web_dir = expand_web_format();
  }

  return true;
}

mapping parse_package() {
  mapping result = ([]);

  parse_build_id(build_id_file, result);
  if(!result->build) {
    write("Failed to parse build id.\n");
    return result;
  }

  if( !configure_project(result->build) ) {
    write("Failed to set up project.\n");
    return result;
  }

  parse_machine_id(machine_id_file, result);
  if(!result->nodename || !result->platform) {
    write("Failed to parse machine id.\n");
    return result;
  }
  debug("Build: %O Host: %O Platform: %O Testname: %O\n",
	result->build, result->nodename, result->platform,
	result->testname);

  if(!result->status) {
    parse_log(main_log_file, result);
    if(!result->tasks)
      write("No tasks found in result log.\n");
    else
      count_compilation_warnings(result);
  }

  find_system(result);

  return result;
}


string compute_dest_dir(mapping result)
{
  // Numbers only: nothing from the package goes into the path.
  return web_dir + (int)result->build + "_" + (int)result->system;
}

// Empty the work dir (the current directory) in Pike, whatever the
// names in it are (dot files, names that start with "-", directories).
// Returns false if something stays.
bool empty_working_dir()
{
  foreach(get_dir(".") || ({}), string f)
    Stdio.recursive_rm(f);
  return !sizeof(get_dir(".") || ({}));
}

void clean_working_dir()
{
  if(!empty_working_dir()) {
    write("Unable to empty the working dir %O; left: %O\n",
          getcwd(), get_dir("."));
    exit(1);
  }
}

// The package being processed, as ({ its name while it's processed,
// the name it had before }), or 0.
array(string)|zero current_package;

// Something outside the package failed (a disk, the database): the
// package isn't to blame, so it gets its name back, not counting this
// attempt, and the parser stops for whatever restarts it to try again.
void environment_failed(string msg, mixed ... args)
{
  write(msg, @args);
  if(current_package && !mv(@current_package))
    write("Unable to rename %O back to %O: %s\n",
	  @current_package, strerror(errno()));
  exit(1);
}

// A package that can't be unpacked won't unpack the next time either:
// set it aside like the packages recover() keeps, not to be tried again.
// prefix is "unpack" for one that can't be read, "bad" for one with
// content we refuse.
void unpack_failed(string fn, string prefix, string why)
{
  processed_results[fn]=1;
  write("%s: %s\n", fn, why);
  if(!dry_run)
    recover(fn, prefix, why);
}

// The limits on a result package: how much its files may take together
// (--max-unpacked, in MiB), and how many there may be. A package over
// them is set aside as bad*.
int max_unpacked = 8192 * 1024 * 1024;
int max_files = 1000;

// The name a file from a package is stored under, or 0 to leave it out:
// dot files (such as macOS's ._* files) and names with characters other
// than these, which no client makes.
string|zero stored_name(string name)
{
  if(has_prefix(name, ".") || sizeof(name) > 200)
    return 0;
  string ok;
  sscanf(name, "%[-A-Za-z0-9_.+,=@~]", ok);
  if(ok != name)
    return 0;
  return name;
}

protected string read_exactly(Gz.File gz, int n)
{
  string res = "";
  while(sizeof(res) < n) {
    string data = gz->read(n - sizeof(res));
    if(!data || !sizeof(data))
      break;
    res += data;
  }
  return res;
}

// A number field of a tar header: octal, or base-256 (GNU) if its first
// byte has the high bit set.
protected int tar_number(string field)
{
  if(sizeof(field) && (field[0] & 0x80)) {
    int v = field[0] & 0x7f;
    foreach(field[1..];; int c)
      v = (v << 8) | c;
    return v;
  }
  int v;
  if(sscanf(field, "%*[ ]%o", v) != 2)
    error("Bad number %O in a tar header.\n", field);
  return v;
}

protected int(0..1) tar_checksum_ok(string header)
{
  int stored = tar_number(header[148..155]);
  int unsigned_sum, signed_sum;
  foreach(header; int i; int c) {
    if(i >= 148 && i < 156)
      c = ' ';
    unsigned_sum += c;
    signed_sum += c < 128 ? c : c - 256;
  }
  return stored == unsigned_sum || stored == signed_sum;
}

// Unpacks the gzipped tar archive fn into the working dir, reading it
// in Pike, so that only regular files at the top level are taken, and
// the limits above apply while it's read. Returns a reason to refuse
// the package, or 0. Throws if the archive can't be read.
protected string|zero low_unpack(string fn)
{
  Gz.File gz = Gz.File(fn, "rb");
  multiset(string) seen = (<>);
  int total, files;
  string|zero next_name;

  while(1) {
    string header = read_exactly(gz, 512);
    // Some tars leave out the end blocks.
    if(!sizeof(header))
      break;
    if(sizeof(header) < 512)
      error("Ends in the middle of a tar header.\n");
    if(header == "\0"*512)
      break;
    if(!tar_checksum_ok(header))
      error("Not a tar archive, or a damaged one (header checksum).\n");

    int size = tar_number(header[124..135]);
    int padded = (size + 511) & ~511;
    int type = header[156];
    string name = (header[..99] / "\0")[0];
    if(header[257..261] == "ustar") {
      string prefix = (header[345..499] / "\0")[0];
      if(sizeof(prefix))
	name = prefix + "/" + name;
    }
    if(next_name) {
      name = next_name;
      next_name = 0;
    }

    switch(type) {
    case 'L':	// GNU tar: the long name of the next entry.
    case 'x':	// POSIX: extended attributes of the next entry.
      if(size > 65536)
	return sprintf("a tar extension header of %d bytes", size);
      string ext = read_exactly(gz, padded);
      if(sizeof(ext) < padded)
	error("Ends in the middle of a tar extension header.\n");
      ext = ext[..size-1];
      if(type == 'L')
	next_name = (ext / "\0")[0];
      else
	foreach(ext / "\n", string rec)
	  if(sscanf(rec, "%*d path=%s", string path) == 2)
	    next_name = path;
      continue;
    case 'g':	// POSIX: global extended attributes.
    case 'K':	// GNU tar: the long link target of the next entry.
      if(sizeof(read_exactly(gz, padded)) < padded)
	error("Ends in the middle of a tar extension header.\n");
      continue;
    case '0':
    case 0:
    case '7':
      break;
    case '5':
      if(name == "./" || name == ".")
	continue;
      return sprintf("the directory %O", name);
    default:
      return sprintf("%O, which is not a regular file (tar type %O)",
		     name, sprintf("%c", type));
    }

    if(has_prefix(name, "./"))
      name = name[2..];
    if(has_value(name, "/"))
      return sprintf("%O, whose name contains a slash", name);
    if(name == "" || name == "." || name == "..")
      return sprintf("a file named %O", name);
    if(seen[name])
      return sprintf("%O twice", name);
    seen[name] = 1;
    if(++files > max_files)
      return sprintf("more than %d files", max_files);
    if((total += size) > max_unpacked)
      return sprintf("files of more than %d MiB together",
		     max_unpacked / (1024 * 1024));

    string|zero stored = stored_name(name);
    Stdio.File out;	// 0 for a file left out
    if(stored) {
      out = Stdio.File();
      if(!out->open(stored, "wcx", 0644)) {
	if(errno() == System.EEXIST)
	  return sprintf("%O twice (as %O)", name, stored);
	environment_failed("Unable to create %O in %O: %s\n",
			   stored, getcwd(), strerror(errno()));
      }
    } else
      debug("Leaving out %O.\n", name);

    int left = padded;
    while(left) {
      string data = gz->read(min(left, 65536));
      if(!data || !sizeof(data))
	error("Ends in the middle of %O.\n", name);
      left -= sizeof(data);
      if(out) {
	// The padding after the file's contents isn't written.
	int keep = sizeof(data) - max(0, (padded - size) - left);
	if(keep > 0 && out->write(data[..keep-1]) != keep)
	  environment_failed("Unable to write %O in %O: %s\n",
			     stored, getcwd(), strerror(errno()));
      }
    }
    if(out && !out->close())
      environment_failed("Unable to write %O in %O: %s\n",
			 stored, getcwd(), strerror(errno()));
  }
  gz->close();
  return 0;
}

bool unpack_package(string fn)
{
  string|zero why;
  mixed err = catch { why = low_unpack(fn); };
  if(err) {
    unpack_failed(fn, "unpack", "Unable to unpack: " +
		  String.trim_all_whites(describe_error(err)));
    return false;
  }
  if(why) {
    unpack_failed(fn, "bad", "Refused, since it has " + why + ".");
    return false;
  }
  if(!sizeof(get_dir("."))) {
    unpack_failed(fn, "unpack", "No files in it.");
    return false;
  }
  return true;
}


//
// Main functions
//

// Return true on sucess, but not in dry-run mode.
bool process_package(string fn) {

  clean_working_dir();

  if( !unpack_package(fn) ) {
    // Don't leave a partial package behind: check_settings() refuses
    // to start with anything in the working dir.
    clean_working_dir();
    return false;
  }

  mapping result = parse_package();
  if(dry_run) {
    processed_results[fn]=1;
    werror("%O\n", result);
    return false;
  }

  if(!result->build) {
    recover(fn, "nobuild", "No build id found.");
    return false;
  }
  if(!result->system) {
    recover(fn, "nosys", "No system info found.");
    return false;
  }

  if(!store_files(fn, result))
    return false;

  // Last, so that a parser stopping before this finds it again and
  // finishes the job.
  if(!rm(fn))
    environment_failed("Unable to remove %O: %s\n", fn, strerror(errno()));

  return true;
}

void recover(string fn, string prefix, string logmsg)
{
  clean_working_dir();
  string name = basename(fn);
  string kept = dirname(fn) + "/" + prefix +
    (package_tries(name) >= 0 ? package_name_rest(name) : name);
  if( !mv(fn, kept) ) {
    werror("mv(%s, %s) failed: %s\n", fn, kept, strerror(errno()));
    kept = fn;
  }
  debug("%s Keeping %O.\n", logmsg, kept);
}


// A package is named res<rest> when it arrives. While the parser
// processes it, it's named try<n>-<rest> for its n:th attempt, so that a
// parser that stops in the middle of it (a crash, killed when it ran out
// of memory) knows at its next start. A package it has stopped in the
// middle of max_tries times is set aside as crash<rest>: it would stop
// the parser every time.
constant max_tries = 3;

// How many attempts at the package named name have been made, or -1 if
// the name isn't a waiting package's.
int package_tries(string name)
{
  if(has_prefix(name, "res"))
    return 0;
  int n;
  if(sscanf(name, "try%d-%*s", n) == 2 && n > 0)
    return n;
  return -1;
}

// What follows the res or try<n>- in a waiting package's name.
string package_name_rest(string name)
{
  if(has_prefix(name, "res"))
    return name[3..];
  return (name / "-")[1..] * "-";
}

// The packages waiting in the result dir, oldest first, those the
// parser has started on included.
array(string) waiting_packages()
{
  array(string) names = filter(get_dir(result_dir) || ({}),
			       lambda(string f) {
				 return package_tries(f) >= 0;
			       });
  sort(map(names, package_name_rest), names);
  return names;
}

// Whether the database can be reached.
int(0..1) database_available()
{
  mixed err = catch {
      Sql.Sql db = get_db();
      if(db)
	return 1;
    };
  return 0;
}

// Processes the waiting package name, counting the attempt.
void take_package(string name)
{
  string fn = result_dir + name;
  int tries = package_tries(name);
  if(tries >= max_tries) {
    recover(fn, "crash",
	    sprintf("The parser stopped %d times while processing it.",
		    tries));
    return;
  }

  string trying = result_dir + "try" + (tries + 1) + "-" +
    package_name_rest(name);
  if(!mv(fn, trying))
    environment_failed("Unable to rename %O to %O: %s\n",
		       fn, trying, strerror(errno()));
  debug("Processing %O (attempt %d).\n", trying, tries + 1);

  current_package = ({ trying, fn });
  mixed err = catch { process_package(trying); };
  if(err) {
    write("Processing %O failed:\n%s", trying, describe_backtrace(err));
    if(!database_available())
      environment_failed("The database can't be reached.\n");
    // The package's fault, most likely. It keeps its try name and is
    // tried again in the next pass, until max_tries.
    processed_results[trying] = 1;
    clean_working_dir();
  }
  current_package = 0;
}

// Remove the packages recover() set aside more than keep_failed hours
// ago, by when they were renamed (their ctime).
void remove_old_failed()
{
  if(dry_run || keep_failed <= 0) return;
  int limit = time() - keep_failed*3600;
  foreach(get_dir(result_dir) || ({}), string f) {
    if(!sizeof(filter(failed_prefixes, lambda(string p) {
                                         return has_prefix(f, p);
                                       })))
      continue;
    string fn = result_dir + f;
    Stdio.Stat st = file_stat(fn, 1);
    if(!st || !st->isreg || st->ctime > limit) continue;
    if(rm(fn))
      write("Removed %O, set aside more than %d hours ago.\n",
            fn, keep_failed);
    else
      write("Unable to remove %O: %s\n", fn, strerror(errno()));
  }
  remove_abandoned_uploads();
}

// How many hours an upload the web server is receiving (tmp*) may go
// unwritten before it counts as abandoned and is removed: the upload
// stopped, or the web server did in the middle of it. Its client sends
// it again, since it got no answer.
int abandoned_hours = 6;

// How much free space the parser leaves, in bytes (--min-free and
// --min-free-work, in GiB): it doesn't start on a package while the
// file system it files results on, or the one with its working dir, has
// less free than this. The file system with the results is often
// shared, and when it fills up, everything on it stops.
int min_free = 100 * 1024 * 1024 * 1024;
int min_free_work = 20 * 1024 * 1024 * 1024;

// The free space on the file system that path is on, in bytes, or -1
// if it can't be found.
int free_space(string path)
{
  mapping(string:int) st = filesystem_stat(path);
  if(!st)
    return -1;
  return st->bavail * st->blocksize;
}

// The directory results are filed in: the web dir, or the part of
// --web-format before its first format code.
string|zero web_base_dir()
{
  if(web_format)
    return (web_format / "%")[0];
  return web_dir;
}

int last_space_warning;

// Whether the file systems the parser writes to have room for another
// package. Says why not, at most once an hour.
int(0..1) enough_space()
{
  foreach(({ ({ web_base_dir(), min_free }),
	     ({ work_dir, min_free_work }) }), [string dir, int limit]) {
    if(!dir)
      continue;
    int free = free_space(dir);
    if(free >= 0 && free < limit) {
      if(time() - last_space_warning >= 3600) {
	write("Waiting for space: %O has %d GiB free, less than %d GiB.\n",
	      dir, free / (1024 * 1024 * 1024), limit / (1024 * 1024 * 1024));
	last_space_warning = time();
      }
      return 0;
    }
  }
  return 1;
}

void remove_abandoned_uploads()
{
  if(dry_run)
    return;
  int limit = time() - abandoned_hours*3600;
  foreach(get_dir(result_dir) || ({}), string f) {
    if(!has_prefix(f, "tmp"))
      continue;
    string fn = result_dir + f;
    Stdio.Stat st = file_stat(fn, 1);
    if(!st || !st->isreg || st->mtime > limit)
      continue;
    if(rm(fn))
      write("Removed %O, an upload abandoned more than %d hours ago.\n",
            fn, abandoned_hours);
    else
      write("Unable to remove %O: %s\n", fn, strerror(errno()));
  }
}

// The file in a result dir with the SHA-256 of the package it was filed
// from, to tell the same upload from a different one for the result.
constant package_hash_file = ".xenofarm-package.sha256";

string package_hash(string fn)
{
  Stdio.File f = Stdio.File();
  if(!f->open(fn, "r"))
    environment_failed("Unable to read %O: %s\n", fn, strerror(errno()));
  object h = Crypto.SHA256();
  while(string data = f->read(1024 * 1024)) {
    if(!sizeof(data))
      break;
    h->update(data);
  }
  f->close();
  return String.string2hex(h->digest());
}

// Moves the file from to to, copying it if they are on different file
// systems. Returns false if that fails.
protected int(0..1) move_file(string from, string to)
{
  if(mv(from, to))
    return 1;
  Stdio.File in = Stdio.File(), out = Stdio.File();
  if(!in->open(from, "r") || !out->open(to, "wcx", 0644))
    return 0;
  while(1) {
    string data = in->read(1024 * 1024);
    if(!data)
      return 0;
    if(!sizeof(data))
      break;
    if(out->write(data) != sizeof(data))
      return 0;
  }
  in->close();
  return out->close();
}

// Where uploads for a result that is filed already wait, for an admin
// to see why (the first upload for a result is the one kept). Named
// <build>_<system>-<rest>: when the result is removed, the oldest of
// them is processed in its place (requeue_duplicates()).
string duplicates_dir()
{
  return result_dir + "dup/";
}

// Files the working dir's files in the result dir dest, all of them or
// none: into dest.part, renamed to dest when complete.
protected void file_result(string dest, string hash)
{
  string part = dest + ".part";
  // Left by an attempt that stopped in the middle.
  if(file_stat(part, 1) && !Stdio.recursive_rm(part))
    environment_failed("Unable to remove %O: %s\n", part, strerror(errno()));
  if(!mkdir(part))
    environment_failed("Unable to create %O: %s\n", part, strerror(errno()));
  foreach(get_dir("."), string f)
    if(!move_file(f, part + "/" + f))
      environment_failed("Unable to move %O to %O: %s\n",
			 f, part, strerror(errno()));
  if(Stdio.write_file(part + "/" + package_hash_file, hash + "\n") !=
     sizeof(hash) + 1)
    environment_failed("Unable to write in %O: %s\n", part, strerror(errno()));
  if(!mv(part, dest))
    environment_failed("Unable to rename %O to %O: %s\n",
		       part, dest, strerror(errno()));
}

// Files the result in the working dir from the package fn: its files in
// the result dir, then its rows in the database. The first upload for a
// result is the one kept: another one the same is only stored in the
// database again (it was sent twice, or an attempt stopped after filing
// it), and a different one waits in duplicates_dir(). Returns false if
// the package was set aside.
bool store_files(string fn, mapping result)
{
  string dest = compute_dest_dir(result);
  string hash = package_hash(fn);

  if(file_stat(dest)) {
    string filed = read_start(dest + "/" + package_hash_file);
    if(!filed || String.trim_all_whites(filed) != hash) {
      string dir = duplicates_dir();
      string name = basename(fn);
      string kept = dir + (int)result->build + "_" + (int)result->system +
	"-" + (package_tries(name) >= 0 ? package_name_rest(name) : name);
      clean_working_dir();
      if(!Stdio.is_dir(dir) && !mkdir(dir))
	environment_failed("Unable to create %O: %s\n", dir, strerror(errno()));
      if(!mv(fn, kept))
	environment_failed("Unable to rename %O to %O: %s\n",
			   fn, kept, strerror(errno()));
      write("%O is filed already from another upload; keeping %O.\n",
	    dest, kept);
      return false;
    }
    debug("%O is filed already from this upload.\n", dest);
  } else
    file_result(dest, hash);

  store_result(result);
  return true;
}

// Moves the oldest upload waiting in duplicates_dir() for a result that
// is no longer filed (removed by an admin) back to be processed.
void requeue_duplicates()
{
  mapping(string:array(string)) queues = ([]);
  foreach(get_dir(duplicates_dir()) || ({}), string name) {
    if(sscanf(name, "%d_%d-%s", int build, int system, string rest) == 3)
      queues[build + "_" + system] += ({ name });
  }
  foreach(queues; string key; array(string) queue) {
    [int build, int system] = (array(int))(key / "_");
    if(!configure_project(build))
      continue;
    string dest = compute_dest_dir(([ "build": build, "system": system ]));
    if(file_stat(dest))
      continue;
    array(string) rests = map(queue, lambda(string n) {
				       return (n / "-")[1..] * "-";
				     });
    sort(rests, queue);
    string back = result_dir + "res" + rests[0];
    if(mv(duplicates_dir() + queue[0], back))
      write("%O is no longer filed; %O is processed for it.\n", dest, back);
    else
      write("Unable to rename %O to %O: %s\n",
	    duplicates_dir() + queue[0], back, strerror(errno()));
  }
}

void check_settings(void|int(0..1) no_result_dir) {
  if(!xfdb && !dry_run) {
    write("No database found.\n");
    exit(1);
  }

  if(!work_dir) {
    write("No work dir found.\n");
    exit(1);
  }
  if(work_dir[-1]!='/')
    work_dir += "/";
  if(!file_stat(work_dir) || !file_stat(work_dir)->isdir) {
    write("Working directory %s does not exist.\n", work_dir);
    exit(1);
  }
  cd(work_dir);
  // FIXME: Check write privileges.
  if(sizeof(get_dir("."))) {
    // Left by a parser that stopped in the middle of a package. The
    // package is still in the result dir, so it will be tried again.
    write("Emptying the working dir %O: %O\n", work_dir, get_dir("."));
    clean_working_dir();
  }

  if(!dry_run && !multi_project) {
    if(!web_dir) {
      write("No web dir found.\n");
      exit(1);
    }
    if(web_dir[-1]!='/')
      web_dir += "/";
    if(!file_stat(web_dir)) {
      write("%s does not exist.\n", web_dir);
      exit(1);
    }
    if(!file_stat(web_dir)->isdir) {
      write("%s is no directory.\n", web_dir);
      exit(1);
    }
    // FIXME: Check web dir write privileges.
  }

  if(!no_result_dir) {
    if(!result_dir) {
      write("No result dir found.\n");
      exit(1);
    }
    if(result_dir[-1]!='/')
      result_dir += "/";
    if(!file_stat(result_dir) || !file_stat(result_dir)->isdir) {
      write("Result directory %s does not exist.\n", result_dir);
      exit(1);
    }
    // Made here rather than with the first duplicate, so that it can
    // be watched for (for an admin to see why clients upload twice).
    if(!dry_run && !Stdio.is_dir(duplicates_dir()) &&
       !mkdir(duplicates_dir())) {
      write("Unable to create %O: %s\n", duplicates_dir(), strerror(errno()));
      exit(1);
    }
  }

  if(verbose) {
    if(xfdb) write("Database   : %s\n", xfdb->host_info());
    write("Work dir   : %s\n", work_dir);
    if(web_dir && !multi_project) write("Web dir    : %s\n", web_dir);
    if(result_dir) write("Result dir : %s\n", result_dir);
    write("\n");
  }
}

void got_termination_request(int sig)
{
  keep_going = 0;
  debug("Initiating a clean shutdown.  This can take some time...\n");
}

int main(int num, array(string) args) {
  int (0..1) once_only = 0;
  write(prog_id);

  foreach(Getopt.find_all_options(args, ({
    ({ "db",        Getopt.HAS_ARG, "--db"           }),
    ({ "dry",       Getopt.NO_ARG,  "--dry-run"      }),
    ({ "help",      Getopt.NO_ARG,  "--help"         }),
    ({ "keepfailed", Getopt.HAS_ARG, "--keep-failed" }),
    ({ "maxunpacked", Getopt.HAS_ARG, "--max-unpacked" }),
    ({ "minfree",   Getopt.HAS_ARG, "--min-free"     }),
    ({ "minfreework", Getopt.HAS_ARG, "--min-free-work" }),
    ({ "once",      Getopt.NO_ARG,  "--once"         }),
    ({ "poll",      Getopt.HAS_ARG, "--poll"         }),
    ({ "resultdir", Getopt.HAS_ARG, "--result-dir"   }),
    ({ "verbose",   Getopt.NO_ARG,  "--verbose"      }),
    ({ "webdir",    Getopt.HAS_ARG, "--web-dir"      }),
    ({ "workdir",   Getopt.HAS_ARG, "--work-dir"     }),
  }) ),array opt)
    {
      switch(opt[0])
      {
      case "db":
	xfdb = Sql.Sql( sqlurl = opt[1] );
	break;

      case "dry":
	dry_run = 1;
	verbose = 1;
	break;

      case "help":
	write(prog_doc);
	return 0;

      case "keepfailed":
	keep_failed = (int)opt[1];
	break;

      case "minfree":
	min_free = (int)opt[1] * 1024 * 1024 * 1024;
	break;

      case "minfreework":
	min_free_work = (int)opt[1] * 1024 * 1024 * 1024;
	break;

      case "maxunpacked":
	max_unpacked = (int)opt[1] * 1024 * 1024;
	break;

      case "once":
	once_only = 1;

      case "poll":
	result_poll = (int)opt[1];
	break;

      case "resultdir":
	result_dir = opt[1];
	break;

      case "verbose":
	verbose = 1;
	break;

      case "webdir":
	web_dir = opt[1];
	break;

      case "webformat":
	web_format = opt[1];
	break;

      case "workdir":
	work_dir = opt[1];
	break;
      }
    }

  args -= ({ 0 });
  if(sizeof(args)>1) {
    check_settings(1);
    foreach(args[1..], string fn) {
      debug("Begin processing result %O\n", fn);
      process_package(fn);
    }
    return 0;
  }

  check_settings();

  signal(signum("TERM"), got_termination_request);
  signal(signum("INT"), got_termination_request);

  while(keep_going) {
    int(0..1) got_any;
    remove_old_failed();
    if(mixed err = catch(requeue_duplicates()))
      write("Looking at %O failed:\n%s", duplicates_dir(),
	    describe_backtrace(err));
    foreach(waiting_packages(), string name) {
      if(processed_results[result_dir + name])
	continue;
      if(!dry_run && !enough_space())
	break;
      take_package(name);
      got_any = 1;
      if (once_only || !keep_going)
	break;
    }

    if (post_script && got_any && Process.system(post_script)) {
      werror("Postscript %O failed\n", post_script);
    }

    if (once_only)
	return 0;

    sleep(result_poll, 1);
    sleep(0);
  }

}

constant prog_id = "Xenofarm generic result parser\n";
constant prog_doc = #"
result_parser.pike <arguments> [<result files>]
--db         The database URL, e.g. mysql://localhost/xenofarm.
--dry-run    Do not store any results or alter any files outside
             of the working directory.
--help       Displays this text.
--keep-failed
             How many hours to keep a result file that could not be
             processed (renamed from res* to nobuild*, nosys*, dup*,
             unpack*, bad* or crash*) before removing it. Default 32;
             0 keeps them.
--max-unpacked
             How many MiB the files of a result package may take
             together. A larger package is set aside as bad*. Default
             8192.
--min-free   How many GiB must be free on the file system with the web
             dir for the parser to start on a package. Default 100.
--min-free-work
             The same for the file system with the work dir. Default
             20.
--once       Run just once.
--poll       How often the result directory is checked for new
             result files.
--result-dir Where incoming result files are read from.
--verbose    Send messages about everything that happens to stdout.
--web-dir    Where the contents of the result files should be
             copied to.
--web-format Alternative to --web-dir with formatting options.
--work-dir   Where temporary files should be put.
";
