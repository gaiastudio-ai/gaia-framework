#!/usr/bin/env bash
# lock-file-packages.sh — which packages does a lock file hold? Sourced, not run.
#
# The osv-scanner adapter compares these packages with the ones in the report,
# so that a lock file counts as scanned only when all of them are there.
#
# Lock files are written by tools, so the layout of each kind is fixed. An
# entry that does not have it is given out as unclear, never left out.
#
# Sourcing changes no shell options. Works with bash 3.2 and any POSIX awk.

# lock_file_packages <format> <file>
# Prints one line for each package, fields separated by a tab:
#   P <name> <version>   has a version, so the report must hold it
#   L <name>             comes from a folder, an address or a code repository;
#                        there is no published version to look up
#   U <text>             an entry that cannot be read
# For renv.lock a P line has a fourth field, the repository of the package.
# Returns 0, 1 when the file cannot be read, or 2 when packages of this format
# are not counted (requirements.txt, pom.xml and formats not known here).
lock_file_packages() {
  [ -r "$2" ] || return 1
  case "$1" in
    package-lock.json|composer.lock|Pipfile.lock|packages.lock.json|renv.lock|conan.lock)
      _lock_json_packages "$1" "$2" ;;
    pnpm-lock.yaml) _lock_pnpm_packages "$2" ;;
    yarn.lock) _lock_yarn_packages "$2" ;;
    Cargo.lock|poetry.lock|pdm.lock) _lock_toml_packages "$2" ;;
    Gemfile.lock|gradle.lockfile|mix.lock|pubspec.lock|go.mod) _lock_line_packages "$1" "$2" ;;
    *) return 2 ;;
  esac
}

# JSON. Every value of the file counts, also a second one behind the first.
_lock_json_packages() {
  jq -r -s --arg format "$1" '
    def clean: tostring | gsub("[\\x00-\\x1f]"; "?");
    def p($n; $v): "P\t\($n | clean)\t\($v | clean)";
    def l($n): "L\t\($n | clean)";
    # Version 1 of package-lock.json: packages inside packages.
    def nested: (.dependencies // {}) | to_entries[] | .key as $k | .value
      | ((.version // "") as $v
         | if $v | startswith("npm:") then
             ($v[4:] | capture("^(?<n>.[^@]*)@(?<v>.*)$") // null) as $a
             | if $a == null then "U\t\($k | clean)" else p($a.n; $a.v) end
           elif $v | test("^[0-9]") then p($k; $v)
           else l($k) end),
        nested;
    def conan_ref($kind): capture("^(?<n>[^/]+)/(?<v>[^@#%:]+)") as $r
      | if $kind == "P" then p($r.n; $r.v) else l($r.n) end;
    .[] |
    if type != "object" then "U\t\($format)"
    elif $format == "package-lock.json" then
      if (.packages // {}) != {} then
        .packages | to_entries[] | select(.key | contains("node_modules/"))
        | select(.value.link != true)
        | (.value.name // (.key | split("node_modules/") | last)) as $n
        | if .value.version then p($n; .value.version) else l($n) end
      else nested end
    elif $format == "composer.lock" then
      ((.packages // []) + (."packages-dev" // []))[] | p(.name; .version)
    elif $format == "Pipfile.lock" then
      to_entries[] | select(.key != "_meta") | .value | to_entries[]
      | if (.value.version // "") | startswith("==") then p(.key; .value.version[2:]) else l(.key) end
    elif $format == "packages.lock.json" then
      (.dependencies // {})[] | to_entries[] | select(.value.type != "Project")
      | if .value.resolved then p(.key; .value.resolved) else l(.key) end
    elif $format == "renv.lock" then
      (.Packages // {}) | to_entries[]
      | (.value.Package // .key) as $n
      | if .value.Version and ((.value.Source // "Repository") | IN("Repository", "Bioconductor", "CRAN"))
        then p($n; .value.Version) + "\t" + (.value.Repository // .value.Source // "" | clean) else l($n) end
    else
      ((.requires // []) + (.build_requires // []) + (.python_requires // []) | .[] | conan_ref("P")),
      ((.config_requires // [])[] | conan_ref("L")),
      ((.graph_lock.nodes // {})[] | .ref // empty | conan_ref("P"))
    end' "$2" 2>/dev/null
}

# pnpm-lock.yaml, versions 5 to 9.
_lock_pnpm_packages() {
  LC_ALL=C awk '
    function bare(s) {
      sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s)
      if (s ~ /^\047.*\047$/ || s ~ /^".*"$/) s = substr(s, 2, length(s) - 2)
      return s
    }
    function unclear(s) { gsub(/[\001-\037]/, "?", s); print "U\t" substr(s, 1, 80) }
    # The package of the entry that ends here.
    function finish(   k, n, v, i, parts, count) {
      if (key == "") return
      k = key; key = ""
      if (format < 6) {
        count = split(k, parts, "/")
        v = parts[count]; sub(/[_(].*/, "", v)
        n = count > 1 ? parts[count - 1] : ""
        if (count > 2 && parts[count - 2] ~ /^@/) n = parts[count - 2] "/" n
      } else {
        sub(/^\//, "", k); sub(/\(.*/, "", k)
        # A name may begin with @, so look behind its first character.
        i = index(substr(k, 2), "@")
        n = i ? substr(k, 1, i) : k
        v = i ? substr(k, i + 2) : ""
        # <host>/<name>: the address of another registry.
        if (n !~ /^@/) sub(/^[^\/@]*\.[^\/@]*\//, "", n)
      }
      if (name != "") n = name
      if (version != "") v = version
      if (n == "") unclear(k)
      else if (v ~ /^[0-9]/) print "P\t" n "\t" v
      else print "L\t" n
    }
    NR == 1 { sub(/^\357\273\277/, "") }
    { sub(/\r$/, "") }
    /^---([ \t]|$)/ || /^\.\.\.[ \t]*$/ { finish(); inside = 0; format = 0; next }
    /^[ \t]*(#|$)/ { next }
    /^[^ \t]/ {
      finish(); inside = 0; indent = 0
      if ($0 ~ /^lockfileVersion:/) { v = $0; sub(/^[^:]*:/, "", v); format = bare(v) + 0 }
      else if ($0 ~ /^["\047]?packages["\047]?[ \t]*:/) {
        rest = $0; sub(/^[^:]*:[ \t]*/, "", rest); sub(/#.*/, "", rest); rest = bare(rest)
        if (rest == "") { inside = 1; if (!format) unclear("lockfileVersion is missing") }
        else if (rest != "{}") unclear($0)
      }
      # Not the layout that pnpm writes.
      else if ($0 ~ /^[{]/ && $0 !~ /^[{][ \t]*[}]/) unclear($0)
      next
    }
    !inside { next }
    {
      match($0, /^ */); depth = RLENGTH
      if (!indent) indent = depth
      line = substr($0, depth + 1)
      if (depth == indent && line ~ /^:([ \t]|$)/ && key != "") {
        # The value of a long key that stands on its own line.
        line = bare(substr(line, 2)); inner = 0
      } else if (depth == indent) {
        finish(); name = version = ""; inner = 0
        if (line ~ /^\? /) key = bare(substr(line, 3))
        else if (line ~ /^"[^"]*":/ || line ~ /^\047[^\047]*\047:/) { key = substr(line, 2); sub(substr(line, 1, 1) ":.*", "", key) }
        else if (line ~ /:[ \t]*$/) { key = line; sub(/:[ \t]*$/, "", key) }
        else if (match(line, /: /)) key = substr(line, 1, RSTART - 1)
        else unclear(line)
        next
      } else if (depth < indent) { unclear(line); next }
      else if (!inner) inner = depth
      if (inner && depth != inner) next
      if (line ~ /^name:/) name = bare(substr(line, 6))
      else if (line ~ /^version:/) version = bare(substr(line, 9))
    }
    END { finish() }' "$1"
}

# yarn.lock of yarn 1 and of the later versions.
_lock_yarn_packages() {
  LC_ALL=C awk '
    function strip(s) { gsub(/"/, "", s); sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    # <name>@<range>, or <alias>@npm:<name>@<range>
    function package(s,   i, n, r) {
      i = index(substr(s, 2), "@")
      if (!i) return s
      n = substr(s, 1, i); r = substr(s, i + 2)
      if (r ~ /^npm:.[^@]*@/) { r = substr(r, 5); i = index(substr(r, 2), "@"); n = substr(r, 1, i) }
      return n
    }
    function finish() {
      if (head == "") return
      if (version == "") print "U\t" substr(head, 1, 80)
      else if (version !~ /-use\.local$/) print "P\t" package(source == "" ? head : source) "\t" version
      head = ""
    }
    { sub(/\r$/, "") }
    /^#/ || /^[ \t]*$/ || /^:/ { next }
    /^[^ \t]/ {
      finish(); version = source = ""
      head = $0; sub(/^\? /, "", head); sub(/:[ \t]*$/, "", head)
      if (head == "__metadata" || head ~ /^[{]/) { head = ""; next }
      sub(/,.*/, "", head); head = strip(head)
      next
    }
    /^  version:? / { version = $0; sub(/^  version:? /, "", version); version = strip(version) }
    /^  resolution: / { source = $0; sub(/^  resolution: /, "", source); source = strip(source) }
    END { finish() }' "$1"
}

# Cargo.lock, poetry.lock, pdm.lock: one [[package]] table for each package.
_lock_toml_packages() {
  LC_ALL=C awk '
    function value(s) { sub(/^[^=]*=[ \t]*/, "", s); sub(/[ \t]*(#.*)?$/, "", s); gsub(/["\047]/, "", s); return s }
    function finish() {
      if (inside) print (name == "" ? "U\t[[package]] without a name" : version == "" ? "L\t" name : "P\t" name "\t" version)
      inside = 0
    }
    { sub(/\r$/, "") }
    /^[ \t]*\[\[package\]\]/ { finish(); inside = open = 1; name = version = ""; next }
    /^\[/ { open = 0; next }
    open && /^name[ \t]*=/ { name = value($0) }
    open && /^version[ \t]*=/ { version = value($0) }
    END { finish() }' "$1"
}

_lock_line_packages() {
  LC_ALL=C awk -v format="$1" '
    function bare(s) { gsub(/["\047]/, "", s); sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function pub_finish() {
      if (name != "" && source == "hosted") print (version == "" ? "U\t" name : "P\t" name "\t" version)
      else if (name != "" && source != "sdk") print "L\t" name
      name = ""
    }
    { sub(/\r$/, "") }
    format == "Gemfile.lock" && /^    [^ ].* \(.*\)$/ {
      version = $2; gsub(/[()]/, "", version); sub(/-.*/, "", version)
      print "P\t" $1 "\t" version
    }
    format == "gradle.lockfile" && !/^#/ && !/^empty=/ && !/^[ \t]*$/ {
      sub(/=.*/, "")
      if (split($0, part, ":") == 3) print "P\t" part[1] ":" part[2] "\t" part[3]; else print "U\t" substr($0, 1, 80)
    }
    format == "mix.lock" {
      rest = $0
      while (match(rest, /[{]:(hex|git|path), *(:"[^"]*"|:[A-Za-z0-9_]+|"[^"]*"), *"[^"]*"/)) {
        found = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH)
        if (found !~ /^[{]:hex/) continue
        split(found, part, /, */); sub(/^:/, "", part[2])
        print "P\t" bare(part[2]) "\t" bare(part[3])
      }
    }
    format == "pubspec.lock" {
      if ($0 ~ /^[^ ]/) { pub_finish(); inside = ($0 ~ /^packages:/) }
      else if (inside && $0 ~ /^  [^ ].*:[ \t]*$/) { pub_finish(); name = $0; sub(/:[ \t]*$/, "", name); name = bare(name); version = source = "" }
      else if (inside && $0 ~ /^    version:/) { version = substr($0, 13); version = bare(version) }
      else if (inside && $0 ~ /^    source:/) { source = substr($0, 12); source = bare(source) }
    }
    format == "go.mod" {
      sub(/\/\/.*/, ""); gsub(/["`]/, "")
      if ($1 == ")") { block = ""; next }
      if ($2 == "(" || $1 ~ /\($/) { block = $1; sub(/\($/, "", block); next }
      if (block != "") $0 = block " " $0
      if ($1 == "require" && NF >= 3) { count++; path[count] = $2; at[count] = $3 }
      if ($1 == "replace") {
        for (i = 3; i <= NF; i++) if ($i == "=>") {
          old = $2 (i == 4 ? " " $3 : "")
          to[old] = $(i + 1); to_version[old] = $(i + 2)
        }
      }
    }
    END {
      pub_finish()
      for (i = 1; i <= count; i++) {
        old = path[i] " " at[i]
        if (!(old in to)) old = path[i]
        if (!(old in to)) print "P\t" path[i] "\t" at[i]
        else if (to_version[old] != "") print "P\t" to[old] "\t" to_version[old]
        else print "L\t" path[i]
      }
    }' "$2"
}

# lock_file_missing <format> <packages> <report packages>
# Prints the lines of <packages> (see above) that the report does not show: a
# package with a version that is not in it, and every unclear entry. Each line
# of <report packages> is "<name><tab><version>".
lock_file_missing() {
  LC_ALL=C awk -F '\t' -v format="$1" '
    # Names of Python packages are the same in every spelling (PEP 503).
    function id(name, version) {
      if (format ~ /^(poetry|pdm|Pipfile)\.lock$/) { name = tolower(name); gsub(/[-_.]+/, "-", name) }
      sub(/^v/, "", version)
      return name "\t" version
    }
    FILENAME == ARGV[1] { shown[id($1, $2)] = 1; next }
    $1 == "U" || ($1 == "P" && !(id($2, $3) in shown)) { if (!seen[$0]++) print }' "$3" "$2"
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
    renv.lock|mix.lock) format="$1" ;;
    *) return 0 ;;
  esac
  file="$3/$format"
  # For R only copies of CRAN are taken; osv-scanner knows no other repository.
  LC_ALL=C awk -F '\t' -v format="$format" '
    format == "renv.lock" && $4 !~ /^(CRAN|RSPM|PPM|P3M)$/ && $4 !~ /^https?:\/\/(cloud\.r-project\.org|cran\.r-project\.org|cran\.rstudio\.com|packagemanager\.(posit\.co|rstudio\.com))(\/|$)/ { next }
    format == "mix.lock" && $2 !~ /^[a-z][a-z0-9_]*$/ { next }
    $1 == "P" && $2 ~ /^[A-Za-z0-9@._~\/-]+$/ && $3 ~ /^[A-Za-z0-9.!+_-]+$/ { print $2 "\t" $3 }' \
    "$2" > "$file.list"
  [ -s "$file.list" ] || return 0
  if [ "$format" = "poetry.lock" ]; then
    awk -F '\t' '{ printf "[[package]]\nname = \"%s\"\nversion = \"%s\"\n\n", $1, $2 }' "$file.list" > "$file"
  elif [ "$format" = "mix.lock" ]; then
    awk -F '\t' 'BEGIN { print "%{" } END { print "}" }
      { printf "  \"%s\": {:hex, :%s, \"%s\", \"\", [:mix], [], \"hexpm\", \"\"},\n", $1, $1, $2 }' "$file.list" > "$file"
  elif [ "$format" = "renv.lock" ]; then
    jq -R -n '{Packages: ([inputs | split("\t")] | to_entries
      | map({key: "\(.key)", value: {Package: .value[0], Version: .value[1], Source: "Repository", Repository: "CRAN"}})
      | from_entries)}' "$file.list" > "$file"
  else
    jq -R -n '{lockfileVersion: 3, packages: ([inputs | split("\t")] | to_entries
      | map({key: "\(.key)/node_modules/\(.value[0])", value: {name: .value[0], version: .value[1]}})
      | from_entries)}' "$file.list" > "$file"
  fi || return 1
  printf '%s %s\n' "$format" "$file"
}
