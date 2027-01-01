// This is a Roxen WebServer module.
// Copyright 2002 Martin Nilsson

inherit "module";
inherit "roxenlib";
#include <module.h>

constant thread_safe = 1;
constant module_type = MODULE_LOCATION;
constant module_name = "Xenofarm: I/O module";
constant module_doc  = #"This module provides a mount point from which build
packages can be fetched by the clients. It also provides a redirect from
<tt><i>mountpoint</i>/latest</tt> to the most recent build. The time stamps are
parsed from the file names (project-YYYYMMDD-hhmmss.tar.gz) and not from file
stats. At <tt><i>mountpoint</i>/result</tt> this module also accepts HTTP PUTs
of finished results. They are named res, the time, the server's process id
and a random part, e g res1028172584_4711_9f86d081.tar.gz. Roxen keeps a
request's whole body in memory, so set the port's <i>Request data size
limit</i> to a little more than the largest result a client sends.";
constant module_unique = 0;

protected void create() {
  defvar( "mountpoint", "/xenofarm/",
          "Mount point", TYPE_LOCATION|VAR_INITIAL,
          "Where the module will be mounted in the site's virtual file "
          "system." );

  defvar( "distpath", "NONE", "Dist search path",
	  TYPE_DIR|VAR_INITIAL|VAR_NO_DEFAULT,
	  "The directory that contains the files to supply to the clients.");

  defvar( "resultpath", "NONE", "Result search path",
	  TYPE_DIR|VAR_INITIAL|VAR_NO_DEFAULT,
	  "The directory where uploaded results will be stored." );

  defvar( "minfree", 20, "Minimum free space (GiB)", TYPE_INT,
	  "Uploads are refused while the file system with the result "
	  "search path has less free space than this. They get 503 "
	  "Service Unavailable, and clients send them again later." );
}

protected string truncate(string path, int max_len)
{
  if (sizeof(path) <= max_len) return path;
  array(string) segments = path/"/";
  int res_len = sizeof(path);
  for (int i = 2; (res_len > max_len) && i < (sizeof(segments)-2); i++) {
    res_len -= sizeof(segments[i]) + 1;
    if (i == 2) {
      segments[i] = "...";
    } else {
      segments[i] = 0;
    }
  }
  return (segments - ({ 0 })) * "/";
}

string query_name()
{
  return sprintf("%s from %s",
		 truncate(query("mountpoint"), 20),
		 truncate(query("distpath"), 20));
}

string info()
{
  string descr = sprintf("<p><tt>%s</tt> mounted from <tt>%s</tt>.</p>\n",
			 Roxen.html_encode_string(query("mountpoint")),
			 Roxen.html_encode_string(query("distpath")));
  if(!sizeof(downloaded) && !sizeof(uploaded))
    return descr + "<p>No downloads or uploads so far.</p>\n";
  string table = "<table border='1' cellspacing='0' cellpadding='2'>\n"
    "<tr><th>Remote address</th><th>Downloads</th><th>Uploads</th></tr>\n";
  foreach(sort(indices(downloaded + uploaded)), string ip)
    table += sprintf("<tr><td>%s</td><td>%d</td><td>%d</td></tr>\n",
		     ip, downloaded[ip], uploaded[ip]);
  return descr + table + "</table>\n";
}

// User variables
protected string mountpoint;
protected string distpath;
protected string resultpath;

// Info about the latest source distribution
protected string latest;
protected int latest_timestamp;

// Statistics
protected mapping(string:int) downloaded = ([]);
protected mapping(string:int) uploaded = ([]);

void start() {
  mountpoint = query("mountpoint");
  distpath = query("distpath");
  resultpath = query("resultpath");
}

string query_location() {
  return mountpoint;
}

// XXXXXXX/snapshot.tar.gz -> XXXXXXX.tar.gz
protected string in_converter(string f) {
  array tmp = f/"/";
  if(tmp[-1]!="snapshot.tar.gz") return f;
  return tmp[..sizeof(tmp)-2]*"/" + ".tar.gz";
}

// XXXXXXX.tar.gz -> XXXXXXX/snapshot.tar.gz
protected string out_converter(string f) {
  if(!sscanf(f, "%s.tar.gz", f)) return f;
  return f + "/snapshot.tar.gz";
}

// XXXX-YYYYMMDD-hhmmss.suffix -> posix time
protected int dist_mtime(string f) {
#if constant(Calendar_I)
  string ymd, hms;
  catch {
    if( sscanf( reverse(f), "%*s.%s-%s-", hms, ymd)!=3 ) return 0;
    f = reverse(ymd)+"-"+reverse(hms);
    return Calendar.set_timezone("UTC")->parse("%d-%t", f)->unix_time();
  };
  return 0;
#else
  int Y,M,D,h,m,s;
  if( sscanf(f, "%*s-%4d%2d%2d-%2d%2d%2d", Y,M,D,h,m,s)!=7 )
    return 0;
  return mktime(s, m, h, D, M-1, Y-1900, 0, 0);
#endif
}


// Receiving results

// The free space on the file system that path is on, in bytes, or -1
// if it can't be found.
protected int free_space(string path)
{
  mapping(string:int) st = filesystem_stat(path);
  if (!st)
    return -1;
  return st->bavail * st->blocksize;
}

// Receives an uploaded result. Roxen has read the request's whole body
// by now (up to the port's Request data size limit), so it is written
// whole, under a name no other upload has (the time, this process and a
// random part, created exclusively: several instances of this module
// can share the result search path), renamed to res<...> for the result
// parser, and only then acknowledged.
protected mapping receive_result(RequestID id)
{
  if (id->method != "PUT")
    return Roxen.http_low_answer(405, "Results are uploaded with PUT.") +
      ([ "extra_heads": ([ "Allow": "PUT" ]) ]);

  string data = id->data || "";
  if (!sizeof(data))
    return Roxen.http_low_answer(400, "Bad Request - No data.");

  int free = free_space(resultpath);
  if (free >= 0 &&
      free - sizeof(data) < query("minfree") * 1024 * 1024 * 1024)
    return Roxen.http_low_answer(503, "Too little free space.") +
      ([ "extra_heads": ([ "Retry-After": "3600" ]) ]);

  Stdio.File to = Stdio.File();
  string name;
  for (int tries = 0; !name && tries < 10; tries++) {
    name = sprintf("%d_%d_%s.tar.gz", time(), getpid(),
		   String.string2hex(random_string(4)));
    if (!to->open(resultpath + "/tmp" + name, "wcx", 0644))
      name = 0;
  }
  if (!name)
    return Roxen.http_low_answer(503, "Unable to store the result.");

  string tmp = resultpath + "/tmp" + name;
  if (to->write(data) != sizeof(data) || !to->sync() || !to->close() ||
      !mv(tmp, resultpath + "/res" + name)) {
    report_error("Xenofarm: Unable to store %O: %s\n",
		 tmp, strerror(errno()));
    rm(tmp);
    return Roxen.http_low_answer(503, "Unable to store the result.");
  }

  uploaded[id->remoteaddr]++;
  return Roxen.http_low_answer(200, "Transfer Complete.");
}


// API methods

Stat stat_file(string f, RequestID id) {
  if(f=="result")
    return 0;
  if(f=="latest") {
    mapping|Stdio.File res = find_file(f,id);
    if(!res) return 0;
    if(objectp(res)) return res->stat();
    return res->stat;
  }

  Stat s = file_stat( distpath + f );
  if(!s) return 0;

  int mtime = dist_mtime(f);
  if(mtime)
    s[3] = mtime;
  return s;
}

string real_file(string f, RequestID id) {
  f = in_converter(f);
  if(stat_file(f, id))
    return distpath+f;
  return 0;
}

array(string) find_dir(string path, RequestID id) {
  if(path=="")
    return get_dir(distpath) +
      ({ "latest",
	 //	 "latest-green",
	 //	 "most-successful",
      });
  if( file_stat( (path/"/")[0] + ".tar.gz" ) )
    return ({ "snapshot.tar.gz" });
  return 0;
}

mapping|Stdio.File find_file(string path, RequestID id) {

  CACHE(5);

  if(path=="latest") {
    if(latest_timestamp+5 < time()) {
      array files = sort(get_dir(distpath));
      if(sizeof(files)) {
	latest = files[-1];
	latest_timestamp = time();
      }
      else
	return http_low_answer(404, "File not found.");
    }

    return http_redirect( out_converter(mountpoint+latest), id );
  }

  // FIXME
  if(path=="latest-green") {
    Roxen.http_low_answer(404, "File not found.");
    string latestg;
    return http_redirect( out_converter(mountpoint+latestg), id );
  }

  // FIXME
  if(path=="most-successful") {
    Roxen.http_low_answer(404, "File not found.");
    string msuccess;
    return http_redirect( out_converter(mountpoint+msuccess), id );
  }

  if(path=="result")
    return receive_result(id);

  Stdio.File f = Stdio.File( distpath+in_converter(path) );

  if(!f) return Stdio.File( distpath+path );

  Stat s = f->stat();
  s[3] = dist_mtime(path);
  downloaded[id->remoteaddr]++;

  return ([
    "file" : f,
    "type" : "application/octet-stream",
    "stat" : s,
    // Some versions of WebServer doesn't add Last-Modified on HEAD requests.
    "extra_heads" : ([ "Last-Modified" : http_date( s[3] ) ]),
  ]);

}
