// This is a Roxen WebServer module.

// Serves the result files the result parser files. Anyone can upload a
// result, so a file in a result must not be able to run: not on the
// server, as RXML (Roxen's file extension modules, such as the RXML
// parser, handle the files a location module returns as file objects,
// whatever module that is; this one returns result mappings, which they
// never see), and not in the browser, in the site's origin (every answer
// has Content-Security-Policy: sandbox, and X-Content-Type-Options:
// nosniff, and only a few content types are kept).

inherit "module";
#include <module.h>

#if !constant(zero)
typedef int(0..0) zero;
#endif

constant thread_safe = 1;
constant module_type = MODULE_LOCATION;
constant module_name = "Xenofarm: Results";
constant module_doc  = #"Serves the result files that Xenofarm's result
parser files, from its web dir. Only regular files and directories are
served, never through the site's file extension modules (so an uploaded
.rxml or .html file is never parsed as RXML), with headers that keep a
browser from running a file as a page of the site. Dot files, and
symbolic links, are left out.";
constant module_unique = 0;

protected void create()
{
  defvar("mountpoint", "/xenofarm/results/",
	 "Mount point", TYPE_LOCATION|VAR_INITIAL,
	 "Where the results are in the site's virtual file system.");

  defvar("searchpath", "NONE", "Search path",
	 TYPE_DIR|VAR_INITIAL|VAR_NO_DEFAULT,
	 "The directory the result parser files results in (its web dir, "
	 "or the directory that holds its web dirs).");
}

protected string root;

void start()
{
  root = query("searchpath");
  if (!has_suffix(root, "/"))
    root += "/";
}

string query_location()
{
  return query("mountpoint");
}

string query_name()
{
  return sprintf("%s from %s", query("mountpoint"), query("searchpath"));
}

// The answers' headers: a page that a browser runs (the parser's own
// makelog.html, or a file it takes for a page whatever its type) runs
// in a unique origin, with no scripts, and no access to the site.
protected constant headers = ([
  "Content-Security-Policy": "sandbox",
  "X-Content-Type-Options": "nosniff",
]);

// The content types served as they are; anything else is text/plain.
protected constant kept_types = (<
  "text/plain", "application/json", "application/octet-stream",
  "application/x-gzip", "application/gzip", "application/x-tar",
  "image/png", "image/gif", "image/jpeg",
>);

// The result parser's own pages, whose contents it encodes.
protected constant parser_pages = (< "makelog.html" >);

// The real path of the virtual path f, or 0 if a part of it starts
// with a dot (dot files, . and ..), is a symbolic link, or doesn't
// exist.
protected string|zero real_path(string f)
{
  string path = root;
  foreach (f / "/", string part) {
    if (part == "")
      continue;
    if (has_prefix(part, "."))
      return 0;
    path += part;
    Stdio.Stat st = file_stat(path, 1);
    if (!st || st->islnk)
      return 0;
    if (st->isdir)
      path += "/";
  }
  return path;
}

protected Stdio.Stat|zero servable_stat(string path)
{
  Stdio.Stat st = path && file_stat(path, 1);
  if (!st || !(st->isreg || st->isdir))
    return 0;
  return st;
}

Stat stat_file(string f, RequestID id)
{
  return servable_stat(real_path(f));
}

array(string)|zero find_dir(string f, RequestID id)
{
  string path = real_path(f);
  Stdio.Stat st = servable_stat(path);
  if (!st || !st->isdir)
    return 0;
  return filter(get_dir(path) || ({}),
		lambda(string name) {
		  return !has_prefix(name, ".") &&
		    servable_stat(path + name);
		});
}

protected string content_type(string path, RequestID id)
{
  string name = basename(path);
  if (parser_pages[name])
    return "text/html";
  string|array(string) type = id->conf->type_from_filename(name);
  if (arrayp(type))
    type = type[0];
  return kept_types[type] ? type : "text/plain";
}

mixed find_file(string f, RequestID id)
{
  string path = real_path(f);
  Stdio.Stat st = servable_stat(path);
  if (!st)
    return 0;
  if (st->isdir)
    return -1;
  if (!(< "GET", "HEAD" >)[id->method])
    return Roxen.http_low_answer(405, "Method not allowed.") +
      ([ "extra_heads": ([ "Allow": "GET, HEAD" ]) ]);

  Stdio.File file = Stdio.File();
  if (!file->open(path, "r"))
    return 0;
  mapping res = Roxen.http_file_answer(file, content_type(path, id),
				       st->size);
  res->stat = st;
  res->extra_heads = headers + ([]);
  return res;
}
