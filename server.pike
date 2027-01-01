#! /usr/bin/env pike

// Xenofarm server
// By Martin Nilsson
// Made useable on its own by Per Cederqvist

#if !constant(zero)
typedef int(0..0) zero;
#endif

Sql.Sql xfdb;

constant checkin_state_file = "state/checkin.timestamp";

int min_build_distance = 60*60*2;
int fail_build_divisor = 2*6;
int checkin_poll = 60;
int checkin_latency = 60*5;

string project;         	// --project
string web_dir;			// --web-dir
string web_format;		// --web-format
string repository;		// --repository
string cvs_module;		// --cvs-module
string svn_module;		// --svn-module
string repo_name;		// --repo-name
string remote = "origin";	// --remote
array(string) branches = ({});	// --branch
string tag_format;		// --tag
string work_dir;		// --work-dir
string source_transformer;
array(string) update_opts = ({});

int(0..1) verbose;

array(string) ignored_globs = ({ });

int(0..1) keep_going = 1;

// This is a global loop variable used to avoid
// having to pass the current branch through in
// the argument lists everywhere.
string branch;

class CommitId
{
  int unix_time();
  int unix_time_available();
  int create_build_id();
  int build_needed(CommitId new_commit);
  int pending_latency();

  string dist_name()
  {
    object at = Calendar.ISO_UTC.Second("unix", unix_time());
    return sprintf("%s-%s-%s", project,
                  at->format_ymd_short(),
                  at->format_tod_short());
  }
}

class TimeStampCommitId
{
  inherit CommitId;

  int timestamp;
  string export_state;

  void create(int timestamp, string export_state)
  {
    this->timestamp = timestamp;
    this->export_state = export_state;
  }

  int unix_time()
  {
    return timestamp;
  }

  int unix_time_available()
  {
    return true;
  }

  int build_needed(CommitId new_commit)
  {
    return new_commit->unix_time() > unix_time();
  }

  int pending_latency()
  {
    int rv = unix_time() + checkin_latency - time();
    if(rv < 0)
      rv = 0;
    return rv;
  }

  int create_build_id()
  {
    export_started(unix_time(), "");
    persistent_query("INSERT INTO build\n"
		     "SET time = %d, export = 'PASS',\n"
		     "project = %s, remote = %s, branch = %s",
		     unix_time(), project, remote, branch);
    int buildid;
    mixed err = catch {
       buildid = (int)xfdb->query("SELECT LAST_INSERT_ID() AS id")[0]->id;
      };
    if(err) {
      catch(xfdb->query("DELETE FROM build\n"
			"WHERE project=%s AND remote=%s AND branch=%s\n"
			"  AND time=%d",
			project, remote, branch, unix_time()));
      return 0;
    }
    return buildid;
  }
}

class Sha1CommitId
{
  inherit CommitId;

  string commit_id;
  int build_time;
  string export_state;

  void create(string commit_id,
	      int build_time,
	      string export_state)
  {
    this->commit_id = commit_id;
    this->build_time = build_time;
    this->export_state = export_state;
  }

  int unix_time()
  {
    if( !build_time )
      error("build_time not yet set on Git commit %s\n", commit_id);
    return build_time;
  }

  int unix_time_available()
  {
    return !!build_time;
  }

  int build_needed(CommitId new_commit)
  {
    return new_commit->commit_id != commit_id;
  }

  int pending_latency()
  {
    int rv = build_time + checkin_latency - time();
    if(rv < 0)
      rv = 0;
    return rv;
  }

  int create_build_id()
  {
    if(build_time == 0)
      build_time = time();

    export_started(unix_time(), commit_id);
    persistent_query("INSERT INTO build\n"
		     "SET time = %d, export='PASS', commit_id = %s,\n"
		     "    project = %s, remote = %s, branch = %s",
		     unix_time(), commit_id, project, remote, branch);
    int buildid;
    mixed err = catch {
	buildid = (int)xfdb->query("SELECT LAST_INSERT_ID() AS id")[0]->id;
      };
    if(err) {
      catch(xfdb->query("DELETE FROM build\n"
			"WHERE project=%s AND remote=%s AND branch=%s\n"
			"      AND time=%d AND commit_id=%s",
			project, remote, branch, unix_time(), commit_id));
      return 0;
    }
    return buildid;
  }
}

//
// Repository classes
//
string client_type;
class RepositoryClient {

  // Returns the posix time when the latest checkin was committed.
  CommitId get_latest_checkin();

  // This method gets called when the local source tree should
  // be updated.
  void update_source(CommitId commit_id);

  // A string with descriptions of the special arguments this repository
  // client accepts.
  constant arguments = "";

  // This method is called during startup and is fed the command line
  // arguments for parsing.
  void parse_arguments(array(string));

  // Should return the name of the repository module.
  string module();

  // Should return the name of the repository client.
  string name();
}

// Base class for version control systems that cannot check out the
// code as it was at a certain time.  This class instead performs a
// full checkout in get_latest_checkin() and returns the current time,
// and update_source essentially becomes a no-op or a call to
// get_latest_checkin().
class FakeTimeClient {
  inherit RepositoryClient;

  protected int latest_checkin;

  // The get_latest_checkin function should return the (UTC) unixtime of
  // the latest check in. This version actually returns the time we last
  // detected that something has been checked in. That is good enough.
  TimeStampCommitId get_latest_checkin()
  {
    check_work_dir();
    Calendar.TimeRange now = Calendar.Second();
    array(string) log = update_to_current_source();
    latest_checkin = (int)Stdio.read_file(checkin_state_file);
    latest_checkin = time_of_change(log, checkin_state_file,
				    latest_checkin, now);
    return TimeStampCommitId(latest_checkin, "UNKNOWN");
  }

  int time_of_change(array(string) log,
		     string checkin_state_file,
		     int latest_checkin,
		     Calendar.TimeRange now)
  {
    if(sizeof(log))
    {
      debug("Something changed: \n  %s", log * "\n  " + "\n");
      latest_checkin = now->unix_time();
      Stdio.write_file(checkin_state_file, latest_checkin + "\n");
    }
    else {
      debug("Nothing changed\n");
    }

    // Handle a missing checkin_state_file file.  This should only happen
    // the first time server.pike is run.
    if(latest_checkin == 0)
    {
	debug("No check in timestamp found; assuming something changed.\n");
	latest_checkin = now->unix_time();
	Stdio.write_file(checkin_state_file, latest_checkin + "\n");
    }

    return latest_checkin;
  }

  void update_source(TimeStampCommitId when) {
    if(!latest_checkin || when->unix_time() > latest_checkin)
      get_latest_checkin();
  }

  // Check that we have a working copy of the source tree.  Do exit(1)
  // otherwise.
  void check_work_dir();

  // Do "cvs update" or the corresponding command.  Return a non-empty
  // log file if anything changed.
  array(string) update_to_current_source();
}

class CVSClient {
  inherit FakeTimeClient;
  constant arguments =
  "\nCVS specific arguments:\n\n"
  "--cvs-module   The CVS module the server should use.\n"
  "--update-opts  CVS options to append to \"cvs -q update\".\n"
  "               Default: \"-d\". \"--update-opts=-Pd\" also makes sense.\n"
  "--repository   The CVS repository the server should use.\n";

  void parse_arguments(array(string) args) { }

  string module() {
    return cvs_module;
  }

  string name() {
    return "CVS";
  }

  void check_work_dir()
  {
    if(!file_stat(cvs_module) || !file_stat(cvs_module)->isdir) {
      write("Please check out %O inside %O and re-run this script.\n", 
	    cvs_module, work_dir);
      exit(1);
    }
  }

  array(string) update_to_current_source()
  {
    debug("Running cvs update.\n");
    set_status("Running cvs update.");
    object update =
      Process.create_process(({ "cvs", "-q", "update",
				@update_opts }),
			     ([ "cwd"    : cvs_module,
				"stdout" : Stdio.File("tmp/update.log", "cwt"),
				"stderr" : Stdio.File("/dev/null", "cwt") ]));
    if(update->wait())
    {
	write("Failed to update CVS module %O in %O.\n", cvs_module, getcwd());
	exit(1);
    }

    return filter(Stdio.read_file("tmp/update.log") / "\n" - ({ "" }),
		  lambda(string row) { return !has_prefix(row, "? "); });
  }
}

class GitCommitNode {
  string id;
  array(string) parents;
  array(string) files;

  void create(string block)
  {
    array(string) lines = block / "\n";
    if(sizeof(lines) < 1)
      error("Broken Git log output: '%O'.\n", block);

    array(string) fields = lines[0] / " ";
    if(sizeof(fields) < 1)
      error("Broken Git log output: '%O'.\n", block);

    id = fields[0];
    parents = fields[1..];
    files = lines[1..] - ({ "" });
  }

  // Return false if all the files in the node are ignored,
  // true otherwise.
  int commit_wanted()
  {
    foreach(files, string file)
      {
	int ignored = 0;

	foreach(ignored_globs, string glb)
	  if(glob(glb, file))
	    ignored = 1;

	if(!ignored)
	  return 1;
      }
    return 0;
  }
}

class FirstWanted
{
  string last_single = 0;
  string result = 0;
  multiset(string) pending_commits = (< >);

  string feed(GitCommitNode node)
  {
    if( result )
      return result;
    pending_commits[node->id] = 0;
    if(sizeof(pending_commits) == 0)
      last_single = node->id;
    foreach( node->parents, string parent )
      pending_commits[parent] = 1;
    if( node->commit_wanted() )
      result = last_single;
    return result;
  }
}

class GitClient {
  inherit RepositoryClient;
  constant arguments =
    "\nGit specific arguments:\n\n"
    "--repo-name    The name of the repository (inside workdir).\n"
    "--project      The project name.\n"
    "--remote       The remote where the branch is found.\n"
    "--branch       The branch of the repository to monitor.\n";

  string last_commit;

  void parse_arguments(array(string) args) {
    foreach(Getopt.find_all_options(args, ({
      ({ "project", Getopt.HAS_ARG, "--project" }),
      ({ "remote",  Getopt.HAS_ARG, "--remote" }),
      ({ "branch",  Getopt.HAS_ARG, "--branch" }),}) ),array opt)
      {
	switch(opt[0])
	{
	  case "project":
	    project = opt[1];
	    break;
	  case "remote":
	    remote = opt[1];
	    break;
	  case "branch":
	    branches += ({ opt[1] });
	    break;
	}
      }
  }

  string module() {
    return repo_name || branch;
  }

  string name() {
    return "Git";
  }

  string current_commit_id()
  {
    return rev_parse("HEAD");
  }

  string rev_parse(string ref)
  {
    return git_stdout("rev-parse", ref);
  }

  // Run a git command.  Exit if it fails (after having written the
  // output from the command to stdout).  Return the stdout output of
  // the git command, with any trailing whitespace removed.
  string git_stdout(string...args)
  {
    Stdio.File stdout = Stdio.File();
    object stat =
      Process.create_process(({ "git" }) + args,
			     ([ "cwd": module(),
				"stdout" : stdout.pipe() ]));

    string res = stdout.read();
    if(stat->wait())
    {
      write("Failed to run \"git %s\" in %O.\n",
	    args * " ", combine_path(getcwd(), module()));
      exit(1);
    }

    return String.trim_all_whites(res);
  }

  void run_git(string...args)
  {
    git_stdout(@args);
  }

  Sha1CommitId get_latest_checkin()
  {
    check_work_dir();
    get_current_source();
    string commit = first_wanted_commit();
    if(!commit)
      return 0;

    int ctime;
    string raw = git_stdout("cat-file", "commit", commit);
    foreach(raw/"\n", string line) {
      if (!has_prefix(line, "committer ")) continue;
      ctime = (int)((line/" ")[-2]);
      break;
    }

    return Sha1CommitId(commit, ctime, "UNKNOWN");
  }

  // Run "git log" and return the first commit that contains
  // "interesting" changes, skipping changes that only changes files
  // that match the global ignored_globs variable.
  //
  // If a merge is found, it will either return the merge commit, or a
  // commit from the time before the development forked.  If there are
  // any interesting changes during the forked development, the merge
  // commit will be returned.
  string first_wanted_commit()
  {
    Stdio.File stdout = Stdio.File();

    Process.create_process logproc =
      Process.create_process( ({ "git", "log", "--name-only",
				 "--pretty=format:%x00%H %P" }),
			      ([ "cwd": module(),
				 "stdout": stdout.pipe() ]) );

    string buf = "";
    FirstWanted wanted = FirstWanted();
    string|zero res = 0;

    while(string x = stdout.read(8096, 1)) {
      if( !strlen(x) )
	break;
      buf += x;
      array(string) blocks = buf / "\0";
      [buf, blocks] = Array.pop(blocks);
      foreach( blocks, string block ) {
	if( strlen(block) > 0 ) {
	  res = wanted->feed(GitCommitNode(block));
	  if( res )
	    break;
	}
      }

      if( res )
	break;
    }

    if( !res && has_value("\n", buf) )
      res = wanted->feed(GitCommitNode(buf));

    logproc->kill(9);
    logproc->wait();

    return res;
  }

  void check_work_dir()
  {
    if(!file_stat(module()) || !file_stat(module())->isdir
       || !file_stat(combine_path(module(), ".git"))
       || !file_stat(combine_path(module(), ".git"))->isdir) {
      write("Please clone %O to the %O directory and re-run this script.\n", 
	    project, combine_path(work_dir, module()));
      exit(1);
    }
    if(!locks_checked[module()]) {
      remove_stale_locks(combine_path(module(), ".git"));
      locks_checked[module()] = 1;
    }
  }

  // The work trees whose stale locks have been removed in this run.
  multiset(string) locks_checked = (<>);

  // Git makes a lock file (index.lock, refs/heads/<branch>.lock and
  // the like) while it changes a file, and removes it when it's done,
  // also when it's stopped by a signal it can catch. A git killed
  // otherwise (kill -9, out of memory, the machine stopping) leaves it,
  // and every later git command in the tree fails. The server is the
  // only user of its work trees, so at its start, a lock file in one is
  // stale.
  void remove_stale_locks(string dir)
  {
    foreach(get_dir(dir) || ({}), string f) {
      string path = combine_path(dir, f);
      Stdio.Stat st = file_stat(path, 1);
      if(!st)
	continue;
      if(st->isdir && f != "objects")
	remove_stale_locks(path);
      else if(st->isreg && has_suffix(f, ".lock")) {
	write("Removing %O, left by a git that was stopped.\n", path);
	rm(path);
      }
    }
  }

  int working_on_a_branch()
  {
    object symref =
      Process.create_process( ({ "git", "symbolic-ref", "-q", "HEAD" }),
			      ([ "cwd": module(),
				 "stdout": Stdio.File("/dev/null", "cwt") ]) );
    switch( symref->wait() )
      {
      case 0:
	return 1;
      case 1:
	return 0;
      default:
	write("Failed to run git symbolic-ref.\n");
	exit(1);
      }
  }

  string remote_for_branch(string branch_ref)
  {
    string branch;
    if( sscanf(branch_ref, "refs/heads/%s", branch) != 1)
      {
	write("Failed to parse %s as a branch head.\n", branch_ref);
	exit(1);
      }
    return git_stdout("config", sprintf("branch.%s.remote", branch));
  }

  void get_current_source()
  {
    // If the latest update_source() put us on a detached head, move
    // back to the branch we came from.
    if( !working_on_a_branch() )
      checkout("@{-1}");

    // In most cases, we could to "git pull" instead of running "git
    // fetch" and "git reset --hard".  But this works if the branch
    // has been rebased (or if somebody has done "git commit --amend"
    // or something similar).  It also makes it possible to do "git
    // bisect" and push HEAD to a special bisect branch (that will
    // jump all over the place) so that "git bisect" can be used with
    // the autobuilder.

    string my_branch = git_stdout("symbolic-ref", "HEAD");
    if(!my_branch) {
      write("Failed to find current branch\n");
      exit(1);
    }

    debug("Running git fetch.\n");
    set_status("Running git fetch.");
    run_git("fetch", "-p", remote_for_branch(my_branch));

    debug("Updating local git tree.\n");
    set_status("Updating local git tree.");

    string upstream = git_stdout("for-each-ref", "--format=%(upstream)",
				 my_branch);
    run_git("reset", "--hard", upstream);

    string after = current_commit_id();

    if( after != last_commit )
      {
	last_commit = after;
	debug("HEAD is currently at %s\n", last_commit);
      }
  }

  void checkout(string commit_id)
  {
    object stat =
      Process.create_process(({ "git", "checkout", commit_id }),
			     ([ "cwd": module(),
				"stdout" : Stdio.File("tmp/co.log", "cwt"),
				"stderr" : Stdio.File("/dev/null", "cwt") ]));
    if(stat->wait())
    {
      write("Failed to check out %O.\n", commit_id);
      exit(1);
    }
  }

  void update_source(Sha1CommitId commit_id)
  {
    // Shortcut for the common case that we already have the requested
    // version.
    if(current_commit_id() == commit_id->commit_id)
      return;

    checkout(commit_id->commit_id);

    if(current_commit_id() == commit_id->commit_id)
      return;

    write("FATAL: Failed to update tree to %s: got %s.\n",
	  commit_id->commit_id, current_commit_id());
    exit(1);
  }

  void tag_source(int buildno) {
    debug("Running git tag.\n");
    string commit_id = current_commit_id();
    object tag =
      Process.create_process(({ "git", "tag",
				sprintf(tag_format, buildno),
				commit_id }),
			     ([ "cwd": module(),
				"stdout" : Stdio.File("tmp/tag.log", "cwt"),
				"stderr" : Stdio.File("/dev/null", "cwt") ]));
    if(tag->wait())
    {
      write("Failed to tag Git commit %O as %O on branch %O in %O.\n",
	    commit_id, sprintf(tag_format, buildno), branch||"HEAD", getcwd());
      exit(1);
    }
    
    // FIXME: Optional push of the tag?
  }
}

class SVNClient {
  inherit FakeTimeClient;
  constant arguments =
  "\nSVN specific arguments:\n\n"
  "--svn-module   The Subversion module the server should use.\n";

  void parse_arguments(array(string) args) {
    foreach(Getopt.find_all_options(args, ({
      ({ "svn_module",  Getopt.HAS_ARG, "--svn-module" }),}) ),array opt)
      {
	switch(opt[0])
	{
	  case "svn_module":
	    svn_module = opt[1];
	    break;
	}
      }
  }

  string module() {
    return svn_module;
  }

  string name() {
    return "SVN";
  }

  void check_work_dir()
  {
    if(!file_stat(svn_module) || !file_stat(svn_module)->isdir) {
      write("Please check out %O inside %O and re-run this script.\n", 
	    svn_module, work_dir);
      exit(1);
    }
  }

  array(string) update_to_current_source()
  {
    debug("Running svn update.\n");
    set_status("Running svn update.");
    object update =
      Process.create_process(({ "svn", "update" }),
			     ([ "cwd"    : svn_module,
				"stdout" : Stdio.File("tmp/update.log", "cwt"),
				"stderr" : Stdio.File("/dev/null", "cwt") ]));
    if(update->wait())
    {
	write("Failed to update SVN module %O in %O.\n", svn_module, getcwd());
	exit(1);
    }

    return filter(Stdio.read_file("tmp/update.log") / "\n" - ({ "" }),
		  lambda(string row) {
		    return !(has_prefix(row, "? ")
			     ||has_prefix(row, "At revision"));
		  });
  }
}

class StarTeamClient {
  inherit FakeTimeClient;

  string st_module;
  string st_project;
  string st_pwdfile;

  constant arguments =
  "\nStarteam specific arguments:\n\n"
  "--st-module    basename of dir where contents of the view folder will reside.\n"
  "               Similar to the cvs-module option for the CVS client.\n"
  "--st-project   username:password@host:port/project/view/folder/\n"
  "--st-pwdfile   password filename\n";

  void parse_arguments(array(string) args) {
    foreach(Getopt.find_all_options(args, ({
      ({ "st_module",   Getopt.HAS_ARG, "--st-module" }),
      ({ "st_project",  Getopt.HAS_ARG, "--st-project" }),
      ({ "st_pwdfile",  Getopt.HAS_ARG, "--st-pwdfile" }),}) ),array opt)
      {
	switch(opt[0])
	{
	  case "st_module":
	    st_module = opt[1];
	    break;
	  case "st_project":
	    st_project = opt[1];
	    break;
	  case "st_pwdfile":
	    st_pwdfile = opt[1];
	    break;
	}
      }
  }

  string module() {
    return st_module;
  }

  string name() {
    return "StarTeam";
  }

  void check_work_dir()
  {
    //check out into work-dir/st_module
    if(!file_stat(module()) || !file_stat(module())->isdir) {
      write("Please check out %O inside %O and re-run this script.\n", 
	    module(), work_dir);
      exit(1);
    }
  }

  array(string) update_to_current_source()
  {
    debug("Running stcmd co.\n");
    set_status("Running stcmd co.");
    object update =
      Process.create_process(({ "stcmd", "co", "-nologo", "-is", "-p",
				st_project, "-pwdfile", st_pwdfile, "-fp",
				work_dir + "/" + module() }),
			     ([ "cwd"    : module(),
				"stdout" : Stdio.File("tmp/update.log", "cwt"),
				"stderr" : Stdio.File("tmp/update.err", "cwt")
			     ]));
    debug("Ran stcmd co -nologo -is -p " + st_project + " -pwdfile " +
	  st_pwdfile  + " -fp " + work_dir + "/" + module() + "\n");
    if(update->wait())
    {
	write("Failed to check out module %O in %O.\n", module(), getcwd());
	exit(1);
    }

    return filter(Stdio.read_file("tmp/update.log") / "\n" - ({ "" }),
		  lambda(string row) {
		    return has_suffix(row, ": checked out");});
  }
}

class CustomClient {
  inherit FakeTimeClient;

  string custom_module;
  string prog;

  constant arguments =
  "\nCustom client specific arguments:\n\n"
  "--custom_module module argument passed to custom program.\n"
  "--program the custom program to run.\n"
  "(the custom prg will also be passed -D <time>, like CVS)\n";

  void parse_arguments(array(string) args) {
    foreach(Getopt.find_all_options(args, ({
      ({ "module",   Getopt.HAS_ARG, "--custom_module" }),
      ({ "program",   Getopt.HAS_ARG, "--program" }), }) ),array opt)
      {
        switch(opt[0])
        {
          case "module":
            custom_module = opt[1];
            break;
        }
        switch(opt[0])
        {
          case "program":
            prog = opt[1];
            break;
        }
      }
  }

  string module() {
    return custom_module;
  }

  string name() {
    return "Custom";
  }

  void check_work_dir()
  {
    // We assume that the user knows what he is doing, so no checks here.
  }

  array(string) update_to_current_source()
  {
    debug("Running custom client.\n");
    Calendar.TimeRange now = Calendar.Second();
    array cmd = ({ prog, "-D", now->format_time(), custom_module });
    object update =
	Process.create_process( cmd,
			     ([ "cwd"    : work_dir,
				"stdout" : Stdio.File("tmp/update.log", "cwt"),
				"stderr" : Stdio.File("/dev/null", "cwt") ]));
    string actual_command = sprintf("'%s'", cmd * "' '");
    debug("Running custom checker %s\n", actual_command);
    set_status("Running custom checker " + actual_command + ".");
    if(update->wait())
    {
	write("Failed to check for updates using: '%s'.\n", actual_command);
	exit(1);
    }
    write("Checked for updates.\n");
    return Stdio.read_file("tmp/update.log")/"\n"  - ({ "" });
  }
}

RepositoryClient client;

//
// Helper functions
//

void debug(string msg, mixed ... args) {
  if(verbose)
    write("[" + Calendar.ISO.now()->format_tod() + "] "+msg, @args);
}

array persistent_query( string q, mixed ... args ) {
  int(0..) try;
  mixed err;
  array res;
  do {
    try++;
    err = catch {
      res = xfdb->query(q, @args);
    };
    if(err) {
      switch(try) {
      case 1:
	write("Database query failed. Continue to try...\n");
	if(arrayp(err) && sizeof(err) && stringp(err[0]))
	  debug("(%s)\n", err[0][..sizeof(err[0])-2]);
	break;
      case 2..5:
	sleep(1);
	break;
      default:
	// The connection isn't made again here, so a database that was
	// restarted stays out of reach: exit, for whatever runs the server
	// to start it again with a new connection.
	if(try > max_query_tries) {
	  write("The database can't be reached; exiting.\n");
	  exit(1);
	}
	sleep(60);
	if(!try%10) debug("Continue to try... (try %d)\n", try);
      }
    }
  } while(err);
  return res;
}

// How many times persistent_query() tries a query before the server
// exits: about 5 minutes.
int max_query_tries = 10;

// While a snapshot is being made, state/<branch>.export in the work
// dir says which build it is for. The build's row says PASS from the
// start, and a new build is only made for a new commit, so a build
// whose snapshot a stopped server didn't finish (killed, crashed, or
// stopped in the middle of the export, which kills the export) is
// removed at the next start (recover_interrupted_export()), and its
// commit made again.
string export_marker()
{
  return "state/" + replace(branch, "/", "%") + ".export";
}

void export_started(int build_time, string commit_id)
{
  string marker = export_marker();
  string data = build_time + " " + commit_id + "\n";
  if(Stdio.write_file(marker + ".new", data) != sizeof(data) ||
     !mv(marker + ".new", marker)) {
    write("Unable to write %O: %s\n",
	  combine_path(getcwd(), marker), strerror(errno()));
    exit(1);
  }
}

void export_done()
{
  rm(export_marker());
}

// The export for buildid failed. Unless the server was asked to stop
// in the middle of it, which killed the export, the commit is to blame:
// the build is marked FAIL. Otherwise it's made again at the next
// start.
void export_failed(int buildid)
{
  if(!keep_going) {
    debug("The export was stopped; it is made again at the next start.\n");
    return;
  }
  persistent_query("UPDATE build SET export='FAIL' WHERE id=%d", buildid);
  export_done();
}

void recover_interrupted_export()
{
  // Copies of snapshots a stopped server didn't finish (part_name()).
  string dir = web_dir || expand_web_format();
  if(!has_suffix(dir, "/"))
    dir = dirname(dir) + "/";
  foreach(get_dir(dir) || ({}), string f)
    if(has_prefix(f, ".") && has_suffix(f, ".part")) {
      write("Removing %O, a snapshot never finished.\n", dir + f);
      rm(dir + f);
    }

  string marker = export_marker();
  string data = Stdio.read_file(marker);
  if(!data)
    return;
  int build_time;
  string commit_id = "";
  sscanf(data, "%d %s\n", build_time, commit_id);
  if(build_time) {
    write("The snapshot of %s at %d%s was never finished; making it again.\n",
	  branch, build_time, sizeof(commit_id) ? " (" + commit_id + ")" : "");
    if(sizeof(commit_id))
      persistent_query("DELETE FROM build\n"
		       "WHERE project=%s AND remote=%s AND branch=%s\n"
		       "  AND time=%d AND commit_id=%s",
		       project, remote, branch, build_time, commit_id);
    else
      persistent_query("DELETE FROM build\n"
		       "WHERE project=%s AND remote=%s AND branch=%s\n"
		       "  AND time=%d",
		       project, remote, branch, build_time);
  }
  rm(marker);
}

string fmt_time(int t) {
  if(t<60)
    return sprintf("%02d seconds", t);
  if(t/60 < 60)
    return sprintf("%02d:%02d minutes", t/60, t%60);
  return sprintf("%02d:%02d:%02d hours", t/3600, (t%3600)/60, t%60);
}


//
// "API" functions
//

// Should return the (UTC) unixtime of the latest build package made for
// this project.
CommitId get_latest_build()
{
  array res = persistent_query("SELECT time AS latest_build,\n"
			       "  export, commit_id\n"
			       "FROM build\n"
			       "WHERE project = %s AND\n"
			       " remote = %s AND branch = %s\n"
			       "ORDER BY time DESC LIMIT 1",
			       project, remote, branch);
  if(!res || !sizeof(res))
    return 0;
  string latest_state = res[0]->export;
  int ts = (int)(res[0]->latest_build);
  if( res[0]->commit_id )
    return Sha1CommitId(res[0]->commit_id, ts, latest_state);
  else
    return TimeStampCommitId(ts, latest_state);
}

// Return true on success, false on error.
int(0..1) transform_source(string module, string name, string buildid) {
  if(source_transformer) {
    if(Process.create_process( ({ source_transformer, module, name, buildid }),
			       ([]) )->wait() ) {
      write(source_transformer+" failed\n");
      return 0;
    }
  } 
  else {
    string stamp = module+"/buildid.txt";
    if(file_stat(stamp)) {
      write(stamp+" exists!\n");
      exit(1);
    }
    Stdio.write_file(stamp, buildid+"\n");
    if(Process.create_process( ({ "tar", "cf", name+".tar", module }),
			       ([]) )->wait() ) {
      write("Failed to create %s.tar\n", name);
      rm(stamp);
      return 0;
    }
    if(Process.create_process( ({ "gzip", "-9", name+".tar" }), ([]) )->wait() ) {
      write("Failed to compress %s.tar\n", name);
      rm(stamp);
      return 0;
    }
    rm(stamp);
  }
  return 1;
}

string make_build_low(CommitId latest_checkin)
{
  int buildid = latest_checkin->create_build_id();
  string name = latest_checkin->dist_name();

  if (tag_format && client->tag_source) {
    // FIXME: Consider formatting the tag label here
    //        instead of in the tag_source() function.
    set_status("Tagging the source code.");
    client->tag_source(buildid);
  }

  set_status("Creating source code dist.");
  if (!transform_source(client->module(), name, (string)buildid)) {
    export_failed(buildid);
    return 0;
  }

  return name+".tar.gz";
}

void make_build(CommitId timestamp)
{
  debug("Making new build.\n");

  set_status("Updating the source tree.");
  client->update_source(timestamp);
  string build_name = make_build_low(timestamp);
  if(!build_name) {
    write("No source distribution was created by make_build_low...\n");
    return;
  }
  debug("The source distribution %s assembled.\n", build_name);

  string filename;
  if(web_dir) {
    filename = web_dir+(build_name/"/")[-1];
  }
  if(web_format) {
    filename = expand_web_format();
    if( filename[-1] == '/' )
      filename += (build_name/"/")[-1];
  }
  Stdio.mkdirhier(dirname(filename));
  if( !place_package(build_name, filename) ) {
    // Not the commit's fault: the build is made again at the next
    // start.
    write("Unable to move %s to %s: %s\n", build_name, filename,
	  strerror(errno()));
    exit(1);
  }
  export_done();
  build_stored(filename);
}

// Copies the file from to to, the new file not readable by others until
// it's complete. Returns false if that fails.
protected int(0..1) copy_file(string from, string to)
{
  Stdio.File in = Stdio.File(), out = Stdio.File();
  if(!in->open(from, "r") || !out->open(to, "wcx", 0600))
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
  if(!out->close())
    return 0;
  return !catch(chmod(to, 0644));
}

// The name a snapshot is copied to next to where it goes. It starts
// with a dot, so it sorts before the snapshots' names, and clients
// never take it for the latest.
string part_name(string filename)
{
  return combine_path(dirname(filename), "." + basename(filename) + ".part");
}

// Puts the snapshot from in place as to, whole: clients fetch the
// latest one by name, so where it can't be renamed there (the work dir
// and the snapshots are often on different file systems), it's copied
// under part_name() and renamed when complete. Returns false if that
// fails.
int(0..1) place_package(string from, string to)
{
  if(mv(from, to))
    return 1;
  string part = part_name(to);
  rm(part);
  if(!copy_file(from, part) || !mv(part, to)) {
    rm(part);
    return 0;
  }
  rm(from);
  return 1;
}

// This function is called when a source build has been created and
// stored in the file system.  Derived servers may use it to record
// the filename.
void build_stored(string filename)
{
}

string expand_web_format()
{
  return replace(web_format,
		 ([ "%P": project,
		    "%R": remote,
		    "%B": branch ]) + extra_web_formats());
}

// Derived server scripts can override this to support more format
// codes in the --web-format pattern.  The return value should be a
// mapping from format code (such as "%x") to the string that should
// be replaced.
mapping(string:string) extra_web_formats()
{
  return ([ ]);
}

// How much free space the server leaves, in bytes (--min-free and
// --min-free-work, in GiB): it doesn't start on a snapshot while the
// file system it puts snapshots on, or the one with its work dir, has
// less free than this. The file system with the snapshots is often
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

int last_space_warning;

// Whether the file systems the server writes to have room for another
// snapshot. Says why not, at most once an hour.
int(0..1) enough_space()
{
  string dir = web_dir || expand_web_format();
  if(!has_suffix(dir, "/"))
    dir = dirname(dir) + "/";
  foreach(({ ({ dir, min_free }), ({ work_dir, min_free_work }) }),
	  [string path, int limit]) {
    if(!path)
      continue;
    int free = free_space(path);
    if(free >= 0 && free < limit) {
      if(time() - last_space_warning >= 3600) {
	write("Waiting for space: %O has %d GiB free, less than %d GiB.\n",
	      path, free / (1024 * 1024 * 1024),
	      limit / (1024 * 1024 * 1024));
	last_space_warning = time();
      }
      return 0;
    }
  }
  return 1;
}

// Derived server scripts can override this to eg support different
// min distances for different branches, or for different times of
// the day.
int get_min_build_distance()
{
  return min_build_distance;
}

//
// Main program code
//

void check_settings() {
  if(!xfdb) {
    write("No database found.\n");
    exit(1);
  }
  if(work_dir) {
    if(!file_stat(work_dir) || !file_stat(work_dir)->isdir) {
      write("Working directory %s does not exist.\n", work_dir);
      exit(1);
    }
    cd(work_dir);
    mkdir("tmp");		// Ignore errors. It should normally exist.
    mkdir("state");		// Ignore errors. It should normally exist.
    // FIXME: Check write privileges.
  }

  if(!web_dir && !web_format) {
    write("No web dir or web format found.\n");
    exit(1);
  }
  if(web_dir && web_dir[-1]!='/')
    web_dir += "/";
  if(web_dir && !file_stat(web_dir)) {
    write("%s does not exist.\n", web_dir);
    exit(1);
  }
  if(web_dir && !file_stat(web_dir)->isdir) {
    write("%s is no directory.\n", web_dir);
    exit(1);
  }
  // FIXME: Check web dir write privileges.

  if(!client->module()) {
    write("No client module selected.\n");
    exit(1);
  }

  // FIXME: Check CVSROOT?

  if(!project) {
    write("No project set.\n");
    exit(1);
  }

  if (tag_format && !client->tag_source) {
    write("Tagging not supported with the %s client.\n", client->name());
    exit(1);
  }

  if(verbose) {
    write("Client:    : %s\n", client->name());
    write("Database   : %s\n", xfdb->host_info());
    write("Project    : %s\n", project);
    write("Module     : %s\n", client->module());
    write("Repository : %s\n", repository||"(implicit)");
    write("Work dir   : %s\n", work_dir);
    if( web_dir )
      write("Web dir    : %s\n", web_dir);
    if( web_format )
      write("Web format : %s\n", web_format);
    write("\n");
  }
}

RepositoryClient get_client()
{
  switch(client_type)
  {
  case "starteam":
    return StarTeamClient();
  case "cvs":
    return CVSClient();
  case "git":
    return GitClient();
  case "svn":
    return SVNClient();
  case "custom":
    return CustomClient();
  case 0: 			// Default if unset
    return CVSClient();
  default:
    error("Unrecognized client type %O.\n", client_type);
  }
}


void set_status(string intent, void|int when)
{
  if( when )
    intent = sprintf(intent, Calendar.Second(time() + when)->format_time());

  array res = persistent_query("SELECT count(*) AS count\n"
			       "FROM server_status\n"
			       "WHERE project = %s AND remote = %s\n"
			       "AND branch = %s",
			       project, remote, branch);
  if( (int)res[0]->count > 0 )
    xfdb->query("UPDATE server_status"
		" SET updated = NOW(), message = %s"
		" WHERE project = %s AND remote = %s AND branch = %s",
		intent, project, remote, branch);
  else
    xfdb->query("INSERT INTO server_status\n"
		" (project, remote, branch, updated, message)\n"
		" VALUES (%s, %s, %s, NOW(), %s)",
		project, remote, branch, intent);
}


void got_termination_request(int sig)
{
  keep_going = 0;
  debug("Initiating a clean shutdown.  This can take some time...\n");
}

int main(int num, array(string) args)
{
  write(prog_id);
  int (0..1) force_build;
  int (0..1) once_only = 0;
  bool nonblocking = false;

  foreach(Getopt.find_all_options(args, ({
    ({ "client_type", Getopt.HAS_ARG, "--client-type"  }),
    ({ "db",          Getopt.HAS_ARG, "--db"           }),
    ({ "distance",    Getopt.HAS_ARG, "--min-distance" }),
    ({ "force",       Getopt.NO_ARG,  "--force"        }),
    ({ "help",        Getopt.NO_ARG,  "--help"         }),
    ({ "latency",     Getopt.HAS_ARG, "--latency"      }),
    ({ "minfree",     Getopt.HAS_ARG, "--min-free"     }),
    ({ "minfreework", Getopt.HAS_ARG, "--min-free-work" }),
    ({ "module",      Getopt.HAS_ARG, "--cvs-module"   }),
    ({ "reponame",    Getopt.HAS_ARG, "--repo-name" }),
    ({ "once",        Getopt.NO_ARG,  "--once"         }),
    ({ "nonblocking", Getopt.NO_ARG,  "--non-blocking" }),
    ({ "poll",        Getopt.HAS_ARG, "--poll"         }),
    ({ "repository",  Getopt.HAS_ARG, "--repository"   }),
    ({ "tag",         Getopt.HAS_ARG, "--tag"          }),
    ({ "verbose",     Getopt.NO_ARG,  "--verbose"      }),
    ({ "webdir",      Getopt.HAS_ARG, "--web-dir"      }),
    ({ "webformat",   Getopt.HAS_ARG, "--web-format"   }),
    ({ "workdir",     Getopt.HAS_ARG, "--work-dir"     }),
    ({ "transformer", Getopt.HAS_ARG, "--transformer" }),
    ({ "updateopts",  Getopt.HAS_ARG, "--update-opts" }),
  }) ),array opt)
    {
      switch(opt[0])
      {
      case "client_type":
	client_type = opt[1];
	break;

      case "db":
	xfdb = Sql.Sql( opt[1] );
	break;

      case "distance":
	min_build_distance = (int)opt[1];
	break;

      case "force":
	force_build = 1;
	break;

      case "help":
	write(prog_doc);
	foreach(glob("*Client", indices(this)), string pn)
	  write( this[pn]->arguments );
	write("\n");
	return 0;

      case "latency":
	checkin_latency = (int)opt[1];
	break;

      case "minfree":
	min_free = (int)opt[1] * 1024 * 1024 * 1024;
	break;

      case "minfreework":
	min_free_work = (int)opt[1] * 1024 * 1024 * 1024;
	break;

      case "module":
	cvs_module = opt[1];
	break;

      case "reponame":
	repo_name = opt[1];
	break;

      case "once":
	once_only = 1;
	break;

      case "nonblocking":
	nonblocking = true;
	break;

      case "poll":
	checkin_poll = (int)opt[1];
	break;

      case "repository":
	repository = opt[1];
	break;

      case "tag":
	tag_format = opt[1];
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

      case "transformer":
	source_transformer = opt[1];
	break;

      case "updateopts":
	update_opts += ({ opt[1] });
	break;
      }
    }
  if(!sizeof(update_opts))
    update_opts = ({ "-Pd" });

  client = get_client();

  client->parse_arguments(args);
  args -= ({ 0 });

  if(sizeof(args)>1) {
    project = args[1];
  }

  if (!sizeof(branches)) {
    // NB: Default and compat with old modules
    //     that set the global branch variable.
    branches = ({ branch || "HEAD" });
  } else if (nonblocking && (sizeof(branches) > 1)) {
    write("Nonblocking mode is not supported with multiple branches.\n");
    exit(1);
  }

  // Needed to keep some client modules happy.
  branch = branches[0];

  check_settings();

  foreach(branches, branch)
    recover_interrupted_export();
  branch = branches[0];

  signal(signum("TERM"), got_termination_request);
  signal(signum("INT"), got_termination_request);

  if(force_build)
  {
    foreach(branches, branch) {
      set_status("Making a forced build.", 0);
      make_build(client->get_latest_checkin());
      set_status("Exiting.", 0);
    }
    exit(0);
  }

  mapping(string: CommitId) latest_builds = ([]);
  mapping(string:int(0..1)) quiet_mode = ([]);

  foreach(branches, branch) {
    set_status("Starting up...");
    CommitId latest_build = get_latest_build();
    if(latest_build)
      debug("Latest build of branch %s was %s ago.\n",
	    branch,
	    fmt_time(time()-latest_build->unix_time()));
    else
      debug("No previous builds of branch %s found.\n", branch);
    latest_builds[branch] = latest_build;
  }

  while(keep_going)
  {
    int sleep_for = checkin_poll; // poll frequency
    int all_quiet = 1;
    foreach(branches, branch) {
      debug("Examining branch %s...\n", branch);

      int branch_sleep_for = sleep_for;
      do {
	CommitId latest_build = latest_builds[branch];

	if (latest_build) {
	  int delta = time() - latest_build->unix_time();
	  int min_distance = get_min_build_distance();

	  if (latest_build->export_state == "FAIL")
	    min_distance /= fail_build_divisor;

	  if(delta < min_distance) // Enforce minimum time between builds
	  {
	    branch_sleep_for = min_distance - delta;
	    debug("Enforcing minimum build distance. Quarantine left: %s.\n",
		  fmt_time(branch_sleep_for));
	    quiet_mode[branch] = 0;
	    set_status("Waiting until %s to enforce build distance.",
		       branch_sleep_for);
	    continue;
	  }
	}
	else
	{
	  debug("First build. No quarantine.\n");
	}

	CommitId latest_checkin = client->get_latest_checkin();
	if(!latest_checkin && !keep_going) {
	  sleep_for = 0;
	  break;
	}

	if(!quiet_mode[branch]) {
	  if(!latest_checkin)
	    debug("No checkin available\n");
	  else if(latest_checkin->unix_time_available()) {
	    debug("Latest check in was %s ago.\n",
		  fmt_time(time() - latest_checkin->unix_time()));
	  } else {
	    debug("Latest commit was %s.\n", latest_checkin->commit_id);
	  }
	  quiet_mode[branch] = 1;
	}
	if(latest_checkin &&
	   (latest_build ? latest_build->build_needed(latest_checkin) : 1))
	{
	  branch_sleep_for =
	    nonblocking ? 0 : latest_checkin->pending_latency();
	  if(!branch_sleep_for && !enough_space())
	  {
	    set_status("Waiting for free space.");
	    branch_sleep_for = checkin_poll;
	  }
	  else if(!branch_sleep_for)
	  {
	    make_build(latest_checkin);
	    latest_build = get_latest_build();
	    latest_builds[branch] = latest_build;
	  }
	  else // Enforce minimum time of inactivity after a commit
	  {
	    set_status("Will create new build at %s unless new commits found.",
		       branch_sleep_for);
	    debug("A new build is scheduled to run in %s.\n",
		  fmt_time(branch_sleep_for));
	  }
	  quiet_mode[branch] = 0;
	}
	else // Polling for the first post-build-quarantine commit
	{
	  quiet_mode[branch] = 1; // until something happens in the repository
	  set_status("Idle; waiting for new commits.");
	  if( nonblocking )
	  {
	    write("COMMIT_NEED\n");
	    return 0;
	  }
	}
      } while(0);

      all_quiet &= quiet_mode[branch];

      if (!keep_going) break;
      if (branch_sleep_for < sleep_for) sleep_for = branch_sleep_for;
    }

    if( nonblocking )
      {
	write("SLEEP_NEED: %d s.\n", sleep_for);
	return 0;
      }

    if (once_only)
	return 0;

    if(!all_quiet)
      debug("Sleeping for %d seconds...\n", sleep_for);
    sleep(sleep_for, 1);

    // This sleep(0) is here to enforce Pike running the signal
    // handler got_term() before it evaluates the while loop
    // condition.  Without this, if the sleep is interrupted, Pike
    // would still run the loop one more time.
    sleep(0);
  }

  foreach(branches, branch) {
    set_status("Server stopped.");
  }
}

constant prog_id = "Xenofarm generic server\n";
constant prog_doc = #"
server.pike <arguments> <project>
Where the arguments db, cvs-module, web-dir and work-dir are
mandatory and the project is the name of the project.
Possible arguments:

--client-type  The repository client to use, \"cvs\", \"git\", \"svn\",
               \"starteam\" or \"custom\". Defaults to \"cvs\".
--db           The database URL, e.g. mysql://localhost/xenofarm.
--force        Make a new build and exit.
--help         Displays this text.
--latency      The enforced latency between the latest check in and
               when the next build is run. Defaults to 300 seconds
               (5 minutes).
--min-distance The enforced minimum distance between to builds.
               Defaults to 7200 seconds (two hours).
--min-free     How many GiB must be free on the file system with the
               snapshots for a new snapshot to be made. Default 100.
--min-free-work
               The same for the file system with the work dir.
               Default 20.
--once         Run just once.
--non-blocking Never sleep.  Implies --once, but may exit earlier.
               Prints SLEEP_NEED or COMMIT_NEED on the last line when
               appropriate.
--poll         How often the the repository client is queried for new check ins.
               Defaults to every 60 seconds.
--tag          Tag the builds.
--transformer  Program that builds the source package (see README).
--verbose      Send messages about everything that happens to stdout.
--web-dir      Where the outgoing build packages should be put.
--work-dir     Where temporary files should be put.
";
