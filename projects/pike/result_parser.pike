
// Xenofarm Pike result parser
// By Martin Nilsson

inherit "../../result_parser.pike";

constant prog_id = "Xenofarm Pike result parser\n";

string result_dir = "/space/www/pikefarm/in/";
string work_dir = "/space/www/pikefarm/in_work/";
string web_format = "/space/www/pikefarm/results/%B/";
bool multi_project = true;

string sqlurl = "mysql://pikefarm@:/tmp/mariadb101.sock/pikefarm";
Sql.Sql xfdb = Sql.Sql(sqlurl);

void create() {
  foreach(ignored_warnings, string w)
    if(lower_case(w)!=w)
      werror("Warning %O not lower cased.\n");
  foreach(removed_warnings, string w)
    if(lower_case(w)!=w)
      werror("Warning %O not lower cased.\n");
}

// These warnings will not be counted as real warnings.
array(string) ignored_warnings = ({
  "*-read_only_relocs warning*",
  "*warning: no debug symbols in executable*",
  "*warning: using * in statically linked application*",
  "configure: warning: found bash as /*.",
  "configure: warning: defaulting to --with-poll since the os is *.",
  "checking for irritating if-if-else-else warnings... *",
  "configure: warning: no login-related functions",
  "configure: warning: defaulting to unsigned int.",
  "configure: warning: configure script has been "
    "generated with autoconf 2.50 or later.",
  "configure: warning: cleaning the environment from autoconf 2.5x pollution",
  "configure: warning: found bash as /bin/bash.",
  " warning: failed to find the gtk gl widget.  ",
  "configure: warning: rntcc/rntcl/rnticl/rntecl detected.",
  "configure: warning: enabling dynamic modules for win32",
  "configure: warning: no gl or mesagl libraries, disabling gl support.",
  "cc: 1501-245 warning: hard ulimit has been reduced to less than "
    "rlim_infinity.  there may not be enough space to complete the "
    "compilation.",
  "configure: warning: debug malloc requires rtldebug. enabling rtldebug.",
  "warning added -lpthread to $libs!",
  "configure: warning: gnome 1.0.x not supported",
  "makefile:*: warning: overriding commands for target `depend'",
  "makefile:*: warning: ignoring old commands for target `depend'",
  "warnings and notes summary:",
});

constant removed_warnings = ({
  "*warning: no debug symbols in executable*",
  "configure: warning: cleaning the environment from autoconf 2.5x pollution",
  "cc: 1501-245 warning: hard ulimit has been reduced to less than "
    "rlim_infinity.  there may not be enough space to complete the "
    "compilation.",
  "cc1: warning: -fpic ignored (all code is position independent)",
});

void parse_build_id(string fn, mapping res) {
  //TODO: pelix had a local hack to limit this to 65k  
  string file = read_start(fn);
  if(!file || !sizeof(file)) {
    debug("No %s in result package.\n", fn);
    return;
  }

  int build_time;

  if( sscanf(file, "%*stime:%d", build_time)!=2 )
    return;

  // A failing query isn't caught here: with the database away, the
  // package is fine and is to be tried again, not set aside as nobuild.
  array(mapping) rows = get_db()->query("SELECT id FROM build WHERE time=%d",
					build_time);
  if(sizeof(rows))
    res->build = (int)rows[0]->id;
  else
    debug("Build %d not found.\n", build_time);
}

// Check in fixed-size chunks. Some diagnostics occupy a single large line.
protected int verify_log_has_leak(Stdio.File f)
{
  string tail = "";
  while (string data = f->read(65536)) {
    if (!sizeof(data)) break;
    data = tail + data;
    if (has_value(data, "==LEAK==")) return 1;
    tail = data[max(0, sizeof(data) - 7)..];
  }
  return 0;
}

protected int verify_log_failures(Stdio.File f)
{
  int failures = -1;
  string prefix = "";
  while (1) {
    string data = f->read(65536);
    int eof = !sizeof(data || "");
    array(string) lines = (eof ? "\n" : data) / "\n";

    foreach (lines[..<1], string line) {
      // Only the start of each line can contain a test summary.
      line = prefix + line[..1023-sizeof(prefix)];
      prefix = "";
      // The runner can prefix its summaries with a timestamp.
      if (sscanf(line, "%2d:%2d:%2d: %s", int h, int m, int s,
                 string msg) == 4)
        line = msg;
      if (sscanf(line, "Failed tests: %d", int total) == 1)
        return total;
      if (sscanf(line, "Subresult: %d tests, %d failed", int tests,
                 int failed) == 2)
        failures = max(0, failures) + failed;
    }

    if (eof) return failures;
    if (sizeof(prefix) < 1024)
      prefix += lines[-1][..1023-sizeof(prefix)];
  }
}

void parse_log(string fn, mapping res)
{
  // makelog.html is this parser's own page (count_warnings() makes it
  // from compilelog.txt, encoded), and is served as a page: never one
  // from the package.
  rm("makelog.html");

  ::parse_log(fn, res);

  // We sometimes get empty _core-files.
  Stdio.Stat st = file_stat("_core.txt");
  if(st && !st->size)
    rm("_core.txt");
  else
    mv("_core.txt", "core.txt");

  if(!res->tasks) return;
  foreach(res->tasks, array task) {

    if(task[0]=="post_build/verify") {
      // We don't consider verify passed if there was a leak.
      Stdio.File f = Stdio.File();
      if (f->open("verifylog.txt", "r")) {
        int leaked = verify_log_has_leak(f);
        f->close();
        if (leaked) {
          task[1] = "FAIL";
          return;
        }
      }
    }

  }
}

void low_count_compilation_warnings(array x)
{
  ::low_count_compilation_warnings(x);

  if ((x[0] == "post_build/verify") && (x[1] == "FAIL")) {
    Stdio.File f = Stdio.File();
    if (f->open("verifylog.txt", "r")) {
      x[3] = verify_log_failures(f);
      f->close();
    }
  }

  if (x[0] == "post_build/doc/extract_autodoc") {
    Stdio.File log = Stdio.File();
    if (log->open("extract_autodoc.txt", "r")) {
      int failures;
      LineReader lines = LineReader(log);
      while (string line = lines->next_line())
	sscanf(line, "Resolution failed for %d symbols.", failures);
      log->close();
      if (failures) {
        x[3] += failures;
      }
    } else {
      werror("Extraction log missing!\n");
      x[3] += 1;
    }
  }
}

int count_warnings(string fn) {

  // Highlight warnings.
  if(file_stat("compilelog.txt")) {
    Stdio.File f = Stdio.File();
    if (!f->open("compilelog.txt", "r")) return 0;

    Stdio.File out = Stdio.File();
    if (!out->open("makelog.html", "twc")) {
      f->close();
      return ::count_warnings(fn);
    }
    out->write("<pre><a href='#bottom'>Bottom of file</a>\n");

    LineReader lines = LineReader(f, 1);
  newline:
    while(string line = lines->next_line()) {
      string lc_line=lower_case(line);
      line = _Roxen.html_encode_string(line);
      
      if(has_value(lc_line, "warning") ||
	 has_value(lc_line, "(W)")) {
	foreach(removed_warnings, string remove)
	  if(glob(remove,lc_line)) {
	    continue newline;
	  }
	int ignore_warn;
	foreach(ignored_warnings, string ignore)
	  if(glob(ignore,lc_line)) {
	    ignore_warn = 1;
	    break;
	  }
	if (!ignore_warn) {
	  line = "<font style='background: #ff8080'>" + line + "</font>";
	}
      }
      out->write(line + "\n");
    }
    f->close();
    out->write("<a name='bottom'></a></pre>\n");
    out->close();
  }

  return ::count_warnings(fn);
}
