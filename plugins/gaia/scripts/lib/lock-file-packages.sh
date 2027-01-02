#!/usr/bin/env bash
# lock-file-packages.sh — which packages does a lock file hold? Sourced, not run.
#
# The osv-scanner adapter compares these packages with the ones in the report,
# so that a lock file counts as scanned only when all of them are there.
#
# Lock files are written by tools, so the layout of each kind is fixed. Every
# line that can hold a package must have it. What is not known here is given
# out as unclear, never left out.
#
# Sourcing changes no shell options. Works with bash 3.2 and any POSIX awk. No
# tool gets a path as an argument: awk takes one with "=" for a variable.

# lock_file_packages <format> <file>
# Prints one line for each package, fields separated by a tab:
#   P <name> <version>   has a version, so the report must hold it
#   L <name>             comes from a folder, an address or a code repository,
#                        so nobody can look it up for certain. With a version it
#                        has a P line as well. A third field is another reason in
#                        our own words.
#   U <text> [<reason>]  an entry that cannot be read. <text> is from the file.
# The project itself and its own workspaces are no packages.
# For renv.lock a P line has a fourth field, the repository of the package.
# Returns 0, 1 when the file cannot be read, or 2 when packages of this format
# are not counted (requirements.txt, pom.xml and formats not known here).
lock_file_packages() {
  [ -f "$2" ] && [ -r "$2" ] || return 1
  # Code 2 has a meaning of its own, and jq and awk end with it on an error.
  _lock_read "$1" "$2" || { [ "$?" -eq 9 ] && return 2; return 1; }
}

# _lock_read <format> <file>: 9 when the format is not counted.
_lock_read() {
  case "$1" in
    package-lock.json|composer.lock|Pipfile.lock|packages.lock.json|renv.lock|conan.lock)
      _lock_json_packages "$1" < "$2" ;;
    pnpm-lock.yaml|pubspec.lock) _lock_lines _lock_yaml_packages "$1" < "$2" ;;
    yarn.lock) _lock_lines _lock_yarn_packages < "$2" ;;
    Cargo.lock|poetry.lock|pdm.lock) _lock_lines _lock_toml_packages < "$2" ;;
    Gemfile.lock) _lock_lines _lock_gem_packages < "$2" ;;
    gradle.lockfile) _lock_lines _lock_gradle_packages < "$2" ;;
    mix.lock) _lock_lines _lock_mix_packages < "$2" ;;
    go.mod) _lock_lines _lock_go_packages < "$2" ;;
    *) return 9 ;;
  esac || return 1
}

# _lock_lines <reader> [<argument>]: give stdin to the reader. Every kind of
# line end is one, and a byte that would cut a line short is a "?".
_lock_lines() {
  ( set -o pipefail; LC_ALL=C tr '\r\000' '\n?' | LC_ALL=C sed "1s/^$(printf '\357\273\277')//" | "$@" )
}

# Functions for all awk readers.
# shellcheck disable=SC2016  # awk code
_lock_awk='
  function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
  function clean(s) { gsub(/[\001-\037]/, "?", s); return s }
  function published(name, version) { print "P\t" clean(name) "\t" clean(version) }
  function elsewhere(name) { print "L\t" clean(name) }
  function unclear(s, why) { print "U\t" substr(clean(trim(s)), 1, 80) (why == "" ? "" : "\t" why) }
'

# JSON. Every value of the file counts, also a second one behind the first.
_lock_json_packages() {
  jq -r -s --arg format "$1" '
    # A regular expression for every name is slow, so a quick look comes first:
    # a control character is written with a backslash in JSON.
    def clean: tostring | if tojson | contains("\\") then gsub("[\\x00-\\x1f]"; "?") else . end;
    def p($n; $v): "P\t\($n | clean)\t\($v | clean)";
    def l($n): "L\t\($n | clean)";
    def u($t): "U\t\($t | clean | .[0:80])";
    def u($t; $why): u($t) + "\t" + $why;
    def text: type == "string" and length > 0;
    # The address of a folder or a code repository.
    def away: type == "string"
      and (ascii_downcase | (startswith("http") | not) or contains("github.com") or contains("gitlab.com") or contains("bitbucket.org"))
      # A registry for packages, not a repository.
      and (test("^https?://([^/]*@)?gitlab[.]com/api/v4/(projects|groups)/[^/]+/(-/)?packages/npm/"; "i") | not)
      and test("^(git[+:@]|(github|gitlab|bitbucket|gist|ssh|file|link):|[.]{1,2}/|https?://([^/]*@)?(codeload[.])?(github[.]com|gitlab[.]com|bitbucket[.]org)/)"; "i");
    def entry($n; $v; $away):
      if ($n | text | not) then u(""; "an entry without a name")
      else (if $away then l($n) else empty end),
           (if $v | text then p($n; $v) elif $away then empty else u($n; "without a version") end)
      end;
    # Version 1 of package-lock.json: packages inside packages.
    def nested: (.dependencies // {}) | to_entries[] | .key as $k | .value
      | (.version as $v
         | if ($v | text | not) then u($k; "without a version")
           elif $v | startswith("npm:") then
             ($v[4:] | capture("^(?<n>.[^@]*)@(?<v>.+)$") // null) as $a
             | if $a == null then u($k) else p($a.n; $a.v) end
           elif $v | test("^[0-9]") then p($k; $v)
           elif $v | test("^[A-Za-z+]+:|^[.]{0,2}/|^[^ ]+/") then l($k)
           else u("\($k) \($v)") end),
        nested;
    def npm_packages:
      ([to_entries[] | select(.key | contains("node_modules/") | not) | .value
        | (.dependencies, .devDependencies, .optionalDependencies, .peerDependencies) // {}
        | to_entries[] | select(.value | type == "string" and test("^((file|link):|[.]{1,2}(/|$)|~?/)")) | {key: .key, value: true}]
        | from_entries) as $near
      | to_entries[] | .key as $k | .value
      | if type != "object" then u($k)
        elif ($k | contains("node_modules/") | not) then
          # The project or one of its folders.
          if $k != "" and (has("resolved") or has("integrity")) then u($k) else empty end
        else
          (.name // ($k | split("node_modules/") | last)) as $n
          | if .link == true then
              if (.resolved | type == "string" and test("^[A-Za-z+]+:")) then u($k)
              elif $near[$n] or ((.resolved // "") | startswith("../")) then l($n) else empty end
            elif has("version") or has("resolved") then entry($n; .version; .resolved | away)
            else l($n) + "\tno version in the file" end
        end;
    def conan_ref($kind): (if type == "array" then .[0] else . end) as $r
      | (if $r | type == "string" then $r | capture("^(?<n>[^/@#%: ]+)/(?<v>[^/@#%: ]+)([/@#%:]|$)") // null else null end) as $c
      | if $c == null then u($r) elif $kind == "P" then p($c.n; $c.v) else l($c.n) end;
    .[] |
    if type != "object" then u($format)
    elif $format == "package-lock.json" then
      if (.packages // {}) != {} then
        (.packages | npm_packages),
        # npm 6 installs what stands in the second list.
        (nested | select(startswith("P")))
      else nested end
    elif $format == "composer.lock" then
      ((.packages // []) + (."packages-dev" // []))[]
      # Composer writes the spelling of the author, and the database has small
      # letters. With a capital the package is not in the report and looked up
      # again.
      | (.name | if type == "string" then ascii_downcase else . end) as $n
      | entry($n; .version; .dist.type? == "path" or ((.version | type == "string") and (.version | test("^dev-|-dev$"))))
    elif $format == "Pipfile.lock" then
      to_entries[] | select(.key != "_meta") | .value | to_entries[] | .key as $k | .value
      | (any(("git", "hg", "svn", "bzr", "path", "file", "ref", "editable") as $f | has($f); .)) as $away
      | (if $away then l($k) else empty end),
        (if .version == null and $away then empty
         elif .version | text and test("^==[^=*]+$") then p($k; .version[2:])
         elif .version == null then u($k; "without a version")
         else u("\($k) \(.version)") end)
    elif $format == "packages.lock.json" then
      (.dependencies // {})[] | to_entries[] | select((.value.type // "" | ascii_downcase) != "project")
      | entry(.key; .value.resolved; false)
    elif $format == "renv.lock" then
      # The header may give the address of a repository.
      ([(.R.Repositories? // [])[] | {key: (.Name // ""), value: (.URL // "")}] | from_entries) as $url
      | (.Packages // {}) | to_entries[]
      | (.value.Package // .key) as $n | (.value.Source // "Repository") as $s
      | (.value.Repository // $s | tostring) as $r
      | if $s | IN("Repository", "CRAN", "Bioconductor") then
          if (.value.Version | text | not) then u($n; "without a version")
          else p($n; .value.Version) + "\t"
            + (if $s == "Bioconductor" or ("\($r) \($url[$r] // "")" | test("bioc"; "i")) then "Bioconductor"
               elif $r | IN("CRAN", "RSPM", "PPM", "P3M") then $r
               else $url[$r] // $r end | clean) end
        elif $s | ascii_downcase | IN("github", "gitlab", "bitbucket", "git", "git2r", "xgit", "svn", "local", "url", "cellar", "unknown") then l($n)
        else u("\($n) \($s)") end
    else
      ((.requires // []) + (.build_requires // []) + (.python_requires // []) | .[] | conan_ref("P")),
      ((.config_requires // [])[] | conan_ref("L")),
      ((.graph_lock.nodes // {}) | to_entries[] | .key as $k | .value
        | (.pref // .ref) as $r
        # A node with a path is the project itself or a folder beside it.
        | if $k == "0" and ($r == null or .path != null) then empty
          elif .path != null then (if $r == null then empty else $r | conan_ref("L") end)
          elif $r == null then u("node \($k)")
          else $r | conan_ref("P") end)
    end' 2>/dev/null
}

# pnpm-lock.yaml, versions 5 to 9, and pubspec.lock: a map "packages" with one
# entry for each package and its fields below it, in one or more documents. In
# version 13 of pnpm-lock.yaml a document is JSON, with a comma behind the last
# entry too.
_lock_yaml_packages() {
  LC_ALL=C awk -v format="$1" "$_lock_awk"'
    # The text of a value without quotes and comment. Sets odd when it is not
    # written in a simple way.
    function scalar(s) {
      s = trim(s); odd = 0
      if (s ~ /^"[^"\\]*"([ \t]+#.*)?$/) { s = substr(s, 2); sub(/".*/, "", s); return s }
      if (s ~ /^\047[^\047]*\047([ \t]+#.*)?$/) { s = substr(s, 2); sub(/\047.*/, "", s); return s }
      sub(/[ \t]+#.*/, "", s)
      if (s == "" || s ~ /^[][{}&*!|>%@`"\047,?#]/) odd = 1
      return s
    }
    # "<k>: <rest>". Returns 0 when the line is something else.
    function pair(s) {
      if (s ~ /^"[^"\\]*"[ \t]*:([ \t]|$)/) { k = substr(s, 2); sub(/".*/, "", k); rest = substr(s, length(k) + 3) }
      else if (s ~ /^\047[^\047]*\047[ \t]*:([ \t]|$)/) { k = substr(s, 2); sub(/\047.*/, "", k); rest = substr(s, length(k) + 3) }
      else {
        if (s ~ /^[][{}&*!|>%@`"\047,?#]/ || s ~ /^-([ \t]|$)/ || s ~ /^<</ || !match(s, /:([ \t]|$)/)) return 0
        k = substr(s, 1, RSTART - 1); rest = substr(s, RSTART)
        if (k ~ /[ \t]#/) return 0
        k = trim(k)
      }
      sub(/^[ \t]*:/, "", rest); rest = trim(rest)
      if (rest ~ /^#/ || rest ~ /^[{][ \t]*[}][ \t]*(#.*)?$/) { nothing = (rest ~ /^[{]/); rest = "" } else nothing = 0
      return k != ""
    }
    function is_version(s) { return s ~ /^[0-9]+\.[0-9]+(\.[0-9]+)*([.+-][0-9A-Za-z.+_-]*)?$/ }
    # The package of the entry that ends here.
    function finish(   n, v, i, parts, count, away) {
      if (!have) return
      have = 0
      if (format == "pubspec.lock") {
        # Packages with the source sdk are a part of Dart or Flutter.
        if (source == "hosted" && version != "") published(key, version)
        else if (source == "git" || source == "path") elsewhere(key)
        else if (source != "sdk") unclear(key)
        return
      }
      n = v = ""; away = origin
      if (key ~ /^(file|link|https?|ssh|git[a-z+]*):/) away = 1
      else if (layout < 6) {
        count = split(key, parts, "/")
        v = parts[count]; sub(/[_(].*/, "", v)
        n = count > 1 ? parts[count - 1] : ""
        if (count > 2 && parts[count - 2] ~ /^@/) n = parts[count - 2] "/" n
        if (!is_version(v)) { away = count > 2 || away; v = "" }
      } else {
        sub(/^\//, "", key); sub(/\(.*/, "", key)
        # <host>/<name>: the address of another registry.
        if (key ~ /^[^\/@]*[.+][^\/@]*\/(@[^\/@]+\/)?[^\/@]+@/) sub(/^[^\/]*\//, "", key)
        # A name may begin with @, so look behind its first character.
        i = index(substr(key, 2), "@")
        n = i ? substr(key, 1, i) : key
        v = i ? substr(key, i + 2) : ""
        if (!i) sub(/^[^\/@]*\.[^\/@]*\//, "", n)
        if (!is_version(v)) { away = away || v ~ /[:\/]/ || (!i && key ~ /\//); v = "" }
      }
      if (name != "") n = name
      if (version != "") v = version
      if (n == "" && away) n = key
      if (n == "" || (v == "" && !away) || (v != "" && v !~ /^[0-9]/)) { unclear(key); return }
      if (away) elsewhere(n)
      if (v != "") published(n, v)
    }
    # A line of a part that says what each folder of the project depends on. A
    # folder stands only there: "<name>: link:<folder>", or the same as the
    # version below the name. Packages of the workspace are the project itself.
    function link_line(s,   d, v, up) {
      match(s, /^ */); d = RLENGTH
      while (level && at_indent[level] >= d) level--
      if (!pair(substr(s, d + 1))) return
      at_indent[++level] = d; above[level] = k
      if (rest == "") return
      v = scalar(rest); up = above[level - 1]
      if (up == "specifiers") wanted[k] = v
      else if (up ~ /^(d|devD|optionalD)ependencies$/) link(k, v, wanted[k])
      else if (level > 2 && above[level - 2] ~ /^(d|devD|optionalD)ependencies$/) {
        if (k == "specifier") wanted[up] = v; else if (k == "version") link(up, v, wanted[up])
      }
    }
    function link(name, v, specifier) { if (v ~ /^link:/ && specifier !~ /^workspace:/) elsewhere(name) }
    function field(s) {
      if (s ~ /^-([ \t]|$)/) return
      if (!pair(s) || k !~ /^[A-Za-z_][A-Za-z0-9_.-]*$/) { unclear(key ": " s); return }
      if (k == "name" || k == "version" || k == "source") {
        v = scalar(rest)
        if (odd) unclear(key ": " s)
        if (k == "name") name = v; else if (k == "version") version = v; else source = v
      }
      if (k == "resolution" && rest ~ /[{,][ \t]*type:[ \t]*["\047]?(git|directory)/) origin = 1
    }
    # The next word of a JSON document. open[] holds the brackets around it and
    # at[] the key it stands under, for each depth.
    function json_word(t,   c, s) {
      c = substr(t, 1, 1)
      if (!depth) { unclear(t); return }
      if (c == "}" || c == "]") {
        if (open[depth] != (c == "}" ? "{" : "[")) unclear(t)
        depth--
        if (!depth) json = 2
        return
      }
      if (c == ",") { value = 0; return }
      if (c == ":") { if (value || open[depth] != "{") unclear(t); value = 1; return }
      s = (c == "\"" ? substr(t, 2, length(t) - 2) : t)
      if (open[depth] == "{" && !value) { if (c != "\"") unclear(t); at[depth] = s; return }
      if (depth == 1 && at[1] == "lockfileVersion") { layout = int(s + 0); if (layout != 13) unclear(t, "lockfileVersion is not known") }
      if (at[depth - 2] ~ /^(d|devD|optionalD)ependencies$/ && at[1] != "packages" && at[1] != "snapshots") {
        if (at[depth] == "specifier") wanted[at[depth - 1]] = s
        else if (at[depth] == "version") link(at[depth - 1], s, wanted[at[depth - 1]])
      }
      if (at[1] == "packages") {
        if (depth == 1 && c != "{") unclear(t)
        if (depth == 2) {
          finish(); key = at[2]; name = version = source = ""; origin = 0
          if (c != "{" || key == "" || key ~ /\\/) unclear(key); else have = 1
        }
        if (depth == 3 && (at[3] == "name" || at[3] == "version")) {
          if (c != "\"" || t ~ /\\/) unclear(key ": " t)
          if (at[3] == "name") name = s; else version = s
        }
        if (depth == 4 && at[3] == "resolution" && at[4] == "type" && s ~ /^(git|directory)$/) origin = 1
      }
      if (c == "{" || c == "[") { open[++depth] = c; at[depth] = ""; value = 0 }
    }
    function json_line(line) {
      while (1) {
        sub(/^[ \t]+/, "", line)
        if (line == "") return
        if (!match(line, /^"([^"\\]|\\.)*"/) && !match(line, /^[][{}:,]/) && !match(line, /^[A-Za-z0-9.+-]+/)) { unclear(line); return }
        word = substr(line, 1, RLENGTH); line = substr(line, RLENGTH + 1)
        json_word(word)
      }
    }
    /^---([ \t]|$)/ || /^\.\.\.([ \t]|$)/ {
      if (json == 1) unclear("", "the file ends inside a value")
      json = 0
      finish(); inside = layout = top = links = 0
      # Content behind the mark.
      if ($0 !~ /^(---|\.\.\.)[ \t]*(#.*)?$/) unclear($0)
      next
    }
    /^[ \t]*(#|$)/ { next }
    !top && !json && format == "pnpm-lock.yaml" && /^[{][ \t]*("|$)/ {
      json = depth = 1; open[1] = "{"; value = layout = 0; at[1] = ""
      json_line(substr($0, 2)); next
    }
    json { json_line($0); next }
    /^[^ \t]/ {
      finish(); inside = indent = links = 0
      if ($0 ~ /^[{][ \t]*[}][ \t]*$/) next
      if (!pair($0)) { unclear($0); next }
      top = 1
      if (k == "lockfileVersion") { layout = scalar(rest) + 0 }
      if (format == "pnpm-lock.yaml" && rest == "" && k ~ /^(importers|specifiers|(d|devD|optionalD)ependencies)$/) {
        links = level = 1; at_indent[1] = 0; above[1] = k
      }
      if (k != "packages") next
      if (rest != "") unclear($0)
      else if (!nothing) { inside = 1; if (format == "pnpm-lock.yaml" && !layout) unclear("", "lockfileVersion is missing") }
      next
    }
    !top { unclear($0); next }
    links { link_line($0); next }
    !inside { next }
    {
      match($0, /^ */); depth = RLENGTH
      if (!indent) indent = depth
      line = substr($0, depth + 1)
      if (!depth || depth < indent) { unclear(line); next }
      if (depth == indent) {
        if (long_key && line ~ /^:([ \t]|$)/) {
          # The value of a long key that stands on its own line.
          long_key = 0; line = trim(substr(line, 2))
          if (line != "") field(line)
          next
        }
        finish(); name = version = source = ""; inner = origin = long_key = 0
        if (line ~ /^\?[ \t]/) {
          key = scalar(substr(line, 3))
          if (odd) unclear(line); else have = long_key = 1
        }
        else if (!pair(line) || rest != "") unclear(line)
        else { key = k; have = 1 }
        next
      }
      if (!have) next
      if (!inner) inner = depth
      if (depth < inner || line ~ /^\t/) { unclear(line); next }
      if (depth == inner) field(line)
    }
    END { if (json == 1) unclear("", "the file ends inside a value"); finish() }'
}

# yarn.lock of yarn 1 and of the later versions.
_lock_yarn_packages() {
  LC_ALL=C awk "$_lock_awk"'
    function strip(s) { gsub(/"/, "", s); return trim(s) }
    # The value of the field in s, with its name cut off.
    function value(s) {
      sub(/^  "?[a-z]+"?:? /, "", s); s = trim(s)
      if (s !~ /^("[^"\\]+"|[^"\047 ]+)$/) { unclear(head " " s); return "" }
      return strip(s)
    }
    # Sets name and range of <name>@<range>, or <alias>@npm:<name>@<range>
    function split_range(s,   i) {
      i = index(substr(s, 2), "@")
      name = i ? substr(s, 1, i) : s; range = i ? substr(s, i + 2) : ""
      if (range ~ /^npm:.[^@]*@/) {
        s = substr(range, 5); i = index(substr(s, 2), "@")
        name = substr(s, 1, i); range = "npm:" substr(s, i + 2)
      }
      # Without a range yarn 1 keeps "<alias>@npm:<name>". Later versions have a
      # resolution, and there the text behind npm: is a version.
      else if (source == "" && range ~ /^npm:(@[^@\/]+\/)?[A-Za-z0-9._-]*[A-Za-z_-][A-Za-z0-9._-]*$/) { name = substr(range, 5); range = "" }
      return i
    }
    function finish(   parts, count, i, seen, away) {
      if (head == "") return
      count = 1; parts[1] = source
      if (source == "") count = split(head, parts, /, */)
      for (i = 1; i <= count; i++) {
        # A range may hold a comma; what follows it is no package.
        if (!split_range(strip(parts[i])) && i > 1) continue
        if (range ~ /^workspace:/) continue
        away = (range ~ /^[A-Za-z+]+:/ && range !~ /^(npm|patch|catalog|jsr):/) || range ~ /^(git@|\.\.?\/|\/|~\/)/ \
          || range ~ /^[A-Za-z0-9_.-]+\/[^ ]+$/ || name ~ /:/
        if (real != "") name = real
        else if (name ~ /:/) name = strip(parts[i])
        if (name in seen) continue
        seen[name] = 1
        if (away) elsewhere(name)
        if (version == "") unclear(head, "without a version")
        else if (version !~ /-use\.local$/ && name !~ /:/) published(name, version)
        else if (!away) unclear(head)
      }
      head = ""
    }
    /^#/ || /^[ \t]*$/ { next }
    /^:[ \t]*$/ && long_key { long_key = 0; next }
    /^[^ \t]/ {
      finish(); version = source = real = ""; long_key = ($0 ~ /^\? /)
      head = $0; sub(/^\? /, "", head)
      if (!long_key && !sub(/:[ \t]*$/, "", head)) { unclear($0); head = ""; open = 0; next }
      open = 1
      if (head == "__metadata") { head = ""; next }
      if (head !~ /^("[^"\\]*"|[^"\047 ,]+)(, *("[^"\\]*"|[^"\047 ,]+))*$/) { unclear(head); head = "" }
      next
    }
    !open { unclear($0); next }
    /^    / { next }
    !/^  ["A-Za-z]/ { unclear($0); next }
    /^  "?version"?:? / { version = value($0) }
    /^  "?resolution"?: / { source = value($0) }
    /^  "?name"? / { real = value($0) }
    END { finish() }'
}

# Cargo.lock, poetry.lock, pdm.lock: one [[package]] table for each package.
_lock_toml_packages() {
  LC_ALL=C awk "$_lock_awk"'
    # s without texts and comments. Sets long to the quotes of a text that goes
    # on in the next line, and odd when a text does not end.
    function bones(s,   out, c, i) {
      out = ""; odd = 0
      while (match(s, /["\047#]/)) {
        out = out substr(s, 1, RSTART - 1); s = substr(s, RSTART); c = substr(s, 1, 1)
        if (c == "#") return out
        if (substr(s, 1, 3) == c c c) {
          s = substr(s, 4); i = index(s, c c c)
          if (!i) { long = c c c; return out }
          s = substr(s, i + 3)
          while (substr(s, 1, 1) == c) s = substr(s, 2)
        }
        else if (c == "\"" ? match(s, /^"([^"\\]|\\.)*"/) : match(s, /^\047[^\047]*\047/)) s = substr(s, RLENGTH + 1)
        else { odd = 1; return out }
      }
      return out s
    }
    function depth_of(s,   t) { t = s; return gsub(/[[{]/, "", t) - gsub(/[]}]/, "", t) }
    function value(s) {
      sub(/^[^=]*=[ \t]*/, "", s)
      if (s !~ /^("[^"\\]*"|\047[^\047]*\047)[ \t]*(#.*)?$/) { unclear("[[package]] " s); return "" }
      if (s ~ /^"/) { s = substr(s, 2); sub(/".*/, "", s) } else { s = substr(s, 2); sub(/\047.*/, "", s) }
      return s
    }
    function finish() {
      if (inside) {
        if (name == "" || (version == "" && !away)) unclear(name, name == "" ? "[[package]] without a name" : "without a version")
        else {
          if (away) elsewhere(name)
          if (version != "") published(name, version)
        }
      }
      inside = 0
    }
    BEGIN { table = "top" }
    long != "" {
      i = index($0, long)
      if (!i) next
      $0 = substr($0, i + 3); long = ""
      depth += depth_of(bones($0)); next
    }
    /^[ \t]*(#|$)/ { next }
    depth > 0 { depth += depth_of(bones($0)); if (odd) unclear($0); next }
    /^[ \t]*\[/ {
      line = trim($0); double = (line ~ /^\[\[/); sub(/^\[\[?[ \t]*/, "", line)
      if (!match(line, /^[A-Za-z0-9_-]+[ \t]*[].]/)) { finish(); unclear($0); table = "?"; next }
      first = substr(line, 1, RLENGTH); last = substr(first, RLENGTH); sub(/[ \t]*.$/, "", first)
      if (first != "package") { finish(); table = "other" }
      else if (last == "]" && double && line ~ /^package[ \t]*\]\][ \t]*(#.*)?$/) {
        finish(); inside = 1; table = "package"; name = version = ""; away = 0
      }
      else if (last == "." && inside) table = (line ~ /^package\.source[ \t]*\]/ ? "source" : "other")
      else { finish(); unclear($0); table = "?" }
      next
    }
    {
      text = bones($0)
      if (odd || (long == "" && text !~ /=/)) { unclear($0); next }
      line = text; sub(/^[^=]*=/, "", line); depth = depth_of(line)
      if (table != "package" && table != "top" && table != "source") next
      if (!match($0, /^[ \t]*[A-Za-z0-9_-]+[ \t]*=/)) { unclear($0); next }
      key = trim(substr($0, 1, RLENGTH - 1))
      # A project without dependencies has an empty list.
      if (table == "top") { if (key == "package" && $0 !~ /^[ \t]*package[ \t]*=[ \t]*\[[ \t]*\][ \t]*(#.*)?$/) unclear($0) }
      else if (table == "source") { if (key == "type" && $0 ~ /=[ \t]*["\047](git|directory|file|url)["\047]/) away = 1 }
      else if (key == "name") name = value($0)
      else if (key == "version") version = value($0)
      else if (key ~ /^(git|path|url|hg|svn|bzr)$/ || (key == "source" && $0 ~ /=[ \t]*["\047](git|path)\+/)) away = 1
    }
    END { finish(); if (depth > 0 || long != "") unclear("", "the file ends inside a value") }'
}

_lock_gem_packages() {
  LC_ALL=C awk "$_lock_awk"'
    /^[ \t]*$/ { next }
    /^[A-Z][A-Z ]*$/ { part = $0; away = (part == "GIT" || part == "PLUGIN SOURCE"); specs = 0; next }
    part == "" || /^[^ ]/ { unclear($0); next }
    # Only these parts hold packages; the others name them once more.
    part !~ /^(GIT|PATH|GEM|PLUGIN SOURCE)$/ && !/^    [^ ].* \(.*\)$/ { if (/^  specs:/) unclear($0); next }
    /^  specs:[ \t]*$/ { specs = 1; next }
    /^  [a-z_]+:( |$)/ { if (part == "PATH" && /^  remote:/) away = ($2 != "."); next }
    /^    [^ ()]+ \([^ ()]+\)$/ {
      version = $2; gsub(/[()]/, "", version); sub(/-.*/, "", version)
      if (away) elsewhere($1)
      published($1, version)
      next
    }
    specs && /^      [^ ]/ { next }
    { unclear($0) }'
}

_lock_gradle_packages() {
  LC_ALL=C awk "$_lock_awk"'
    /^#/ || /^empty=/ || /^[ \t]*$/ { next }
    {
      line = $0; sub(/=.*/, "", line)
      if (split(line, part, ":") == 3 && line ~ /^[^ \t:]+:[^ \t:]+:[^ \t:]+$/) published(part[1] ":" part[2], part[3])
      else unclear(line)
    }'
}

# mix.lock: one Elixir map, %{"<app>": {:hex, :<package>, "<version>", ...}}.
# Each word of it is read, so that it does not matter how the lines are broken.
_lock_mix_packages() {
  LC_ALL=C awk "$_lock_awk"'
    function bare(s) { sub(/^:/, "", s); gsub(/"/, "", s); return s }
    function finish() {
      if (item[1] == ":hex" && item[2] ~ /^(:|")/ && item[3] ~ /^"[^"\\]+"$/) published(bare(item[2]), bare(item[3]))
      else if (item[1] == ":git" || item[1] == ":path") elsewhere(label)
      else unclear(label " " item[1] " " item[2] " " item[3])
    }
    function word(t) {
      if (t ~ /[[{]$/ && t !~ /^"/) {
        if (!depth && t != "%{") unclear(t)
        if (depth == 1) { if (t != "{" || label == "") unclear(label " " t); at = 1; split("", item) }
        else if (depth == 2) item[at] = t
        open[++depth] = (t == "[" ? "]" : "}")
      }
      else if (t == "}" || t == "]") {
        if (!depth || open[depth] != t) { unclear(t); return }
        depth--
        if (depth == 1) { finish(); label = "" }
      }
      else if (!depth) unclear(t)
      else if (depth == 1) {
        if (t == "," || (t == "=>" && label != "")) return
        if (label != "" || t !~ /^[A-Za-z_"]/) unclear(label " " t)
        label = t; sub(/:$/, "", label); gsub(/"/, "", label)
      }
      else if (depth == 2) { if (t == ",") at++; else item[at] = item[at] t }
    }
    {
      line = $0
      while (1) {
        sub(/^[ \t]+/, "", line)
        if (line == "" || line ~ /^#/) next
        if (!match(line, /^"([^"\\]|\\.)*":?/) && !match(line, /^:"[^"\\]*"/) && !match(line, /^:[A-Za-z_][A-Za-z0-9_@]*[?!]?/) \
          && !match(line, /^[A-Za-z_][A-Za-z0-9_@]*[?!]?:?/) && !match(line, /^(=>|%[{]|[][{},])/) && !match(line, /^[0-9][0-9._]*/)) {
          unclear(line); next
        }
        text = substr(line, 1, RLENGTH); line = substr(line, RLENGTH + 1)
        word(text)
      }
    }
    END { if (depth) unclear("", "the file ends inside an entry") }'
}

_lock_go_packages() {
  LC_ALL=C awk "$_lock_awk"'
    {
      line = $0
      sub(/\/\/.*/, ""); gsub(/["`]/, ""); gsub(/[()]/, " & ")
      if (NF == 0) next
      if (block != "" && $1 == ")") { if (NF > 1) unclear(line); block = ""; next }
      if (block == "" && $2 == "(") {
        if (NF == 2) block = $1; else if (NF != 3 || $3 != ")") unclear(line)
        if ($1 !~ /^(require|replace|exclude|retract|godebug|tool|ignore)$/) unclear(line)
        next
      }
      if (block != "") $0 = block " " $0
      if (/[()]/) { unclear(line); next }
      if ($1 == "require") {
        if (NF != 3 || $3 !~ /^v[0-9]/) { unclear(line); next }
        count++; path[count] = $2; at[count] = $3
      }
      else if ($1 == "replace") {
        i = ($3 == "=>" ? 3 : 4)
        if ($i != "=>" || NF < i + 1 || NF > i + 2) { unclear(line); next }
        old = $2 (i == 4 ? " " $3 : "")
        to[old] = $(i + 1); to_version[old] = $(i + 2)
      }
      else if ($1 !~ /^(module|go|toolchain|godebug|exclude|retract|tool|ignore)$/) unclear(line)
    }
    END {
      if (block != "") unclear("", "the file ends inside a block")
      for (i = 1; i <= count; i++) {
        old = path[i] " " at[i]
        if (!(old in to)) old = path[i]
        if (!(old in to)) published(path[i], at[i])
        else if (to_version[old] != "") published(to[old], to_version[old])
        else elsewhere(path[i])
      }
    }'
}

# lock_file_declared <format> <file>: what a file says that it needs, for the two
# formats that are not counted. osv-scanner 2 passes over some of it without a
# word. One line each, fields separated by a tab:
#   D <name>   a dependency of the project itself
#   O <name>   pom.xml: one below dependencyManagement, a profile or a plugin
#   A          requirements.txt: a line with an address or a folder and no name
#   R          requirements.txt: it includes another file
#   ?          the file is not one that can be read here
# Properties of a pom.xml are filled in only when the file itself sets them.
# Nothing at all means that the file names no package.
lock_file_declared() {
  case "$1" in
    pom.xml) _lock_pom_declared < "$2" ;;
    requirements.txt) _lock_requirements_declared < "$2" ;;
    *) printf '?\n' ;;
  esac
}

_lock_pom_declared() {
  LC_ALL=C awk '
    function filled(s,   i, j, key, rounds) {
      while (++rounds <= 20 && (i = index(s, "${")) && (j = index(substr(s, i), "}"))) {
        key = substr(s, i + 2, j - 3)
        sub(/^pom\./, "project.", key)
        if (!(key in value)) break
        s = substr(s, 1, i - 1) value[key] substr(s, i + j)
      }
      return s
    }
    BEGIN { RS = "<" }
    comment { if (index($0, "-->")) comment = 0; next }
    /^!--/ { if (!index($0, "-->")) comment = 1; next }
    /^[!?]/ || !/^\/?[A-Za-z_]/ { next }
    {
      i = index($0, ">"); tag = i ? substr($0, 1, i - 1) : $0; text = i ? substr($0, i + 1) : ""
      closing = sub(/^\//, "", tag); empty = (tag ~ /\/$/)
      sub(/[ \t\r\n\/].*$/, "", tag); sub(/^.*:/, "", tag)
      gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", text)
    }
    closing {
      if (path ~ /\/dependency$/) { count++; place[count] = path; group[count] = g; name[count] = a }
      sub(/\/[^\/]*$/, "", path); next
    }
    { path = path "/" tag }
    path == "/project" { project = 1 }
    path ~ /\/dependency$/ { g = a = "" }
    path ~ /\/dependency\/groupId$/ { g = text }
    path ~ /\/dependency\/artifactId$/ { a = text }
    path ~ /^\/project\/properties\/[^\/]+$/ { value[tag] = text }
    path ~ /^\/project\/(groupId|artifactId|version)$/ { value["project." tag] = text }
    path ~ /^\/project\/parent\/(groupId|version)$/ { value["project.parent." tag] = text; if (!(("project." tag) in value)) value["project." tag] = text }
    empty { sub(/\/[^\/]*$/, "", path) }
    END {
      if (!project) print "?"
      for (i = 1; i <= count; i++)
        print (place[i] == "/project/dependencies/dependency" ? "D" : "O") "\t" filled(group[i]) ":" filled(name[i])
    }'
}

_lock_requirements_declared() {
  LC_ALL=C awk '
    { sub(/\r$/, ""); line = line $0 }
    line ~ /\\$/ { sub(/\\$/, "", line); next }
    { show(line); line = "" }
    END { show(line) }
    function show(s) {
      sub(/(^|[ \t])#.*$/, "", s); gsub(/^[ \t]+|[ \t]+$/, "", s)
      if (s == "") return
      if (s ~ /^(-r|--requirement)/) { print "R"; return }
      if (s ~ /^(-e|--editable)/) { print "A"; return }
      if (s ~ /^-/) return
      if (match(s, /^[A-Za-z0-9][A-Za-z0-9._-]*/) && substr(s, RLENGTH + 1) ~ /^[ \t]*($|[]=<>!~;@,([])/) print "D\t" substr(s, 1, RLENGTH)
      else print "A"
    }'
}

# lock_file_passed_over <format> <declared> <report packages>: the D and O lines
# whose name is not in the report, and the A lines.
lock_file_passed_over() {
  { awk '{ print "S\t" $0 }' < "$3"; cat < "$2"; } | LC_ALL=C awk -F '\t' -v format="$1" '
    function id(name) {
      if (format == "requirements.txt") { name = tolower(name); gsub(/[-_.]+/, "-", name) }
      return name
    }
    $1 == "S" { shown[id($2)]; next }
    $1 == "A" || (($1 == "D" || $1 == "O") && !(id($2) in shown) && !seen[$0]++)'
}

# lock_file_missing <format> <packages> <report packages>
# Prints the lines of <packages> (see above) that the report does not show: a
# package with a version that is not in it, and every unclear entry. Each line
# of <report packages> is "<name><tab><version>". A Bioconductor package is never
# shown: osv-scanner would look it up as one of CRAN.
lock_file_missing() {
  { awk '{ print "S\t" $0 }' < "$3"; cat < "$2"; } | LC_ALL=C awk -F '\t' -v format="$1" '
    # Names of Python packages are the same in every spelling (PEP 503).
    function id(name, version) {
      if (format ~ /^(poetry|pdm|Pipfile)\.lock$/) { name = tolower(name); gsub(/[-_.]+/, "-", name) }
      sub(/^v/, "", version)
      return name "\t" version
    }
    $1 == "S" { shown[id($2, $3)] = 1; next }
    $1 == "U" || ($1 == "P" && ($4 == "Bioconductor" || !(id($2, $3) in shown))) { if (!seen[$0]++) print }'
}

# lock_file_supplement <format> <missing> <folder>
# Write the packages of <missing> into a lock file of the same ecosystem that
# osv-scanner reads in full, and print "<format> <file>". Only names and
# versions in ordinary characters are taken; they stay in <file>.list. Nothing
# is printed when no package can be handed over this way.
lock_file_supplement() {
  local format file
  case "$1" in
    package-lock.json|yarn.lock|pnpm-lock.yaml) format=package-lock.json ;;
    poetry.lock|pdm.lock|Pipfile.lock) format=poetry.lock ;;
    renv.lock|mix.lock|Cargo.lock|composer.lock) format="$1" ;;
    *) return 0 ;;
  esac
  file="$3/$format"
  # For R only copies of CRAN are taken; osv-scanner knows no other repository.
  LC_ALL=C awk -F '\t' -v format="$format" '
    format == "renv.lock" && $4 !~ /^(CRAN|RSPM|PPM|P3M)$/ && $4 !~ /^https?:\/\/(cloud\.r-project\.org|cran\.r-project\.org|cran\.rstudio\.com)(\/|$)/ && $4 !~ /^https?:\/\/(p3m\.dev|packagemanager\.(posit\.co|rstudio\.com))\/(cran|all)(\/|$)/ { next }
    format == "mix.lock" && $2 !~ /^[a-z][a-z0-9_]*$/ { next }
    $1 == "P" && $2 ~ /^[A-Za-z0-9@._~\/-]+$/ && $3 ~ /^[A-Za-z0-9.!+_-]+$/ { print $2 "\t" $3 }' \
    < "$2" > "$file.list"
  [ -s "$file.list" ] || return 0
  if [ "$format" = "poetry.lock" ]; then
    awk -F '\t' '{ printf "[[package]]\nname = \"%s\"\nversion = \"%s\"\n\n", $1, $2 }' < "$file.list" > "$file"
  elif [ "$format" = "Cargo.lock" ]; then
    # osv-scanner 2 leaves out a crate without a source, 1.7.4 does not.
    awk -F '\t' '{ printf "[[package]]\nname = \"%s\"\nversion = \"%s\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\n\n", $1, $2 }' < "$file.list" > "$file"
  elif [ "$format" = "mix.lock" ]; then
    # osv-scanner 2 passes over an entry whose checksum is missing or short.
    awk -F '\t' 'BEGIN { print "%{" } END { print "}" }
      { printf "  \"%s\": {:hex, :%s, \"%s\", \"%064d\", [:mix], [], \"hexpm\", \"\"},\n", $1, $1, $2, 0 }' < "$file.list" > "$file"
  elif [ "$format" = "composer.lock" ]; then
    jq -R -n '{packages: [inputs
      | split("\t") | {name: .[0], version: .[1]}]}' < "$file.list" > "$file"
  elif [ "$format" = "renv.lock" ]; then
    jq -R -n '{Packages: ([inputs | split("\t")] | to_entries
      | map({key: "\(.key)", value: {Package: .value[0], Version: .value[1], Source: "Repository", Repository: "CRAN"}})
      | from_entries)}' < "$file.list" > "$file"
  else
    jq -R -n '{lockfileVersion: 3, packages: ([inputs | split("\t")] | to_entries
      | map({key: "\(.key)/node_modules/\(.value[0])", value: {name: .value[0], version: .value[1]}})
      | from_entries)}' < "$file.list" > "$file"
  fi || return 1
  printf '%s %s\n' "$format" "$file"
}
