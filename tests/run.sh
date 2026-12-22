#!/bin/bash
# Regression tests for wp-backup. Needs jq; does not need Docker or a real site.
#
#   tests/run.sh                                  # test ../wp-backup
#   WP_BACKUP=/path/to/other/wp-backup tests/run.sh
#
# Each t_* function runs in parallel, in its own fake project under a temp
# directory, with a stub `ddev` first in PATH. A text file stands in for the DB.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WP_BACKUP="$(realpath "${WP_BACKUP:-$HERE/../wp-backup}")"
SUITE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/wp-backup-tests.XXXXXX")" || exit 1
trap 'rm -rf "$SUITE_TMP"' EXIT

# ---------------------------------------------------------------- stub ddev
mkdir "$SUITE_TMP/bin" "$SUITE_TMP/logs"
cat > "$SUITE_TMP/bin/ddev" <<'STUB'
#!/bin/bash
# Like the real ddev, finds the project by walking up from the current
# directory, and fails if that directory has been deleted.
set -euo pipefail
root="$(/bin/pwd -P 2>/dev/null)" || { echo "stub ddev: error determining the current directory" >&2; exit 1; }
while [ ! -f "$root/.ddev/config.yaml" ]; do
    [ "$root" != "/" ] || { echo "stub ddev: could not find a project" >&2; exit 1; }
    root="$(dirname "$root")"
done
case "$*" in
    "export-db --gzip -f "*) gzip -c "$root/.ddev/stub-db.txt" > "$4" ;;
    "import-db --file="*)    gzip -dc "${2#--file=}" > "$root/.ddev/stub-db.txt" ;;
    *) echo "stub ddev: unexpected arguments: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$SUITE_TMP/bin/ddev"

# ---------------------------------------------------------------- helpers
fail() { echo "FAIL: $*"; exit 1; }

# Every file operation in the script under test is relative to SITE, so refuse
# to run it against anything outside this suite's temp directory.
assert_sandboxed() {
    case "$SITE" in
        "$SUITE_TMP"/?*) ;;
        *) fail "refusing to run: '$SITE' is outside $SUITE_TMP" ;;
    esac
}

new_site() {
    SITE="$SUITE_TMP/$1/site"
    mkdir -p "$SITE"/{.ddev,.git,wp-admin} \
        "$SITE"/wp-content/{plugins/alpha,plugins/beta,themes/mytheme/inc,mu-plugins,uploads}
    echo "name: stub" > "$SITE/.ddev/config.yaml"
    local f
    for f in .ddev/stub-db.txt .git/HEAD wp-config.php wp-admin/index.php \
        wp-content/index.php wp-content/object-cache.php \
        wp-content/plugins/alpha/alpha.php "wp-content/plugins/beta/with space.php" \
        wp-content/themes/mytheme/style.css wp-content/themes/mytheme/inc/setup.php \
        wp-content/mu-plugins/mu.php wp-content/uploads/photo.jpg; do
        echo "original $f" > "$SITE/$f"
    done
}

# Change, delete and add something in every area of the site, and change the DB.
mutate_site() {
    local f
    for f in .ddev/stub-db.txt .ddev/config.yaml .git/HEAD wp-config.php wp-content/object-cache.php \
        wp-content/plugins/alpha/alpha.php wp-content/themes/mytheme/style.css \
        wp-content/mu-plugins/mu.php wp-content/uploads/photo.jpg; do
        echo "changed" >> "$SITE/$f"
    done
    rm -r "$SITE/wp-content/plugins/beta" "$SITE/wp-content/themes/mytheme/inc"
    for f in extra.txt wp-content/extra.php wp-content/plugins/extra.php \
        wp-content/themes/extra.php wp-content/mu-plugins/extra.php wp-content/uploads/extra.jpg; do
        echo "added" > "$SITE/$f"
    done
}

# wpb DIR ANSWER ARGS... : run the script from DIR as ddev would, answering prompts.
wpb() {
    local dir="$1" answer="$2"
    shift 2
    assert_sandboxed
    (cd "$dir" && DDEV_APPROOT="$SITE" PATH="$SUITE_TMP/bin:$PATH" "$WP_BACKUP" "$@" <<< "$answer")
}

last_id() { jq -r '.[-1].id' "$SITE/.ddev/backups/index.json"; }
index_count() { jq length "$SITE/.ddev/backups/index.json"; }
members() { tar -tzf "$SITE/.ddev/backups/$1-files.tar.gz" | sort; }

# Paths and checksums of the whole site, except the backups themselves.
snapshot() {
    (cd "$SITE" && find . -path ./.ddev/backups -prune -o \
        \( -type d -printf 'dir  %p\n' -o -type f -exec md5sum {} \; \) | sort -k2)
}

# What each scope owns, as a regex over snapshot lines. The DB is in every scope.
scope_regex() {
    local db='\./\.ddev/stub-db\.txt$'
    case "$1" in
        db)         echo "$db" ;;
        plugins)    echo "$db|\./wp-content/plugins(/|$)" ;;
        themes)     echo "$db|\./wp-content/themes(/|$)" ;;
        extensions) echo "$db|\./wp-content/(plugins|themes|mu-plugins)(/|$)|\./wp-content/[^/]*\.php$" ;;
        full)       echo "$db|\.$|\./([^.]|\.[^d]|\.d[^d])" ;; # everything but .ddev
    esac
}

assert_same() { # LABEL EXPECTED ACTUAL
    [ "$2" = "$3" ] || { diff <(echo "$2") <(echo "$3"); fail "$1"; }
}

# Inside the scope the site must match BEFORE; outside it must match CHANGED.
assert_restored() { # SCOPE BEFORE CHANGED
    local re now
    re="$(scope_regex "$1")"
    now="$(snapshot)"
    assert_same "$1: scope not restored" "$(grep -E "$re" <<< "$2")" "$(grep -E "$re" <<< "$now")"
    assert_same "$1: files outside the scope changed" \
        "$(grep -vE "$re" <<< "$3")" "$(grep -vE "$re" <<< "$now")"
}

round_trip() { # SCOPE [DIR]
    local scope="$1" dir="${2:-$SITE}" before changed
    before="$(snapshot)"
    wpb "$dir" "" "$scope" -n trip
    assert_same "backup changed the site" "$before" "$(snapshot)"
    mutate_site
    changed="$(snapshot)"
    wpb "$dir" y restore "$scope" -n trip
    assert_restored "$scope" "$before" "$changed"
}

# ---------------------------------------------------------------- existing behaviour
t_round_trip_db()         { new_site "${FUNCNAME[0]}"; round_trip db; [ ! -e "$SITE/.ddev/backups/$(last_id)-files.tar.gz" ] || fail "db scope made a files archive"; }
t_round_trip_plugins()    { new_site "${FUNCNAME[0]}"; round_trip plugins; }
t_round_trip_themes()     { new_site "${FUNCNAME[0]}"; round_trip themes; }
t_round_trip_extensions() { new_site "${FUNCNAME[0]}"; round_trip extensions; }
t_round_trip_full()       { new_site "${FUNCNAME[0]}"; round_trip full; }

t_default_scope_is_full_without_ddev_dir() {
    new_site "${FUNCNAME[0]}"
    wpb "$SITE" ""
    local id; id="$(last_id)"
    [[ "$id" == full-* ]] || fail "default scope gave $id"
    local list; list="$(members "$id")"
    grep -qx './wp-config.php' <<< "$list" || fail "wp-config.php missing"
    ! grep -q '\.ddev' <<< "$list" || fail ".ddev was archived"
}

t_declining_restore_changes_nothing() {
    new_site "${FUNCNAME[0]}"
    local scope changed
    for scope in db plugins themes extensions full; do wpb "$SITE" "" "$scope"; done
    mutate_site
    changed="$(snapshot)"
    for scope in db plugins themes extensions full; do
        wpb "$SITE" n restore "$scope"
        assert_same "declined $scope restore changed the site" "$changed" "$(snapshot)"
    done
}

t_restore_by_name_and_id() {
    new_site "${FUNCNAME[0]}"
    local first
    echo one > "$SITE/.ddev/stub-db.txt"; wpb "$SITE" "" db -n same; first="$(last_id)"
    sleep 1.1
    echo two > "$SITE/.ddev/stub-db.txt"; wpb "$SITE" "" db -n same
    sleep 1.1
    echo three > "$SITE/.ddev/stub-db.txt"; wpb "$SITE" "" db -n other
    wpb "$SITE" y restore -n same
    assert_same "by name uses the newest match" two "$(cat "$SITE/.ddev/stub-db.txt")"
    wpb "$SITE" y restore -i "$first"
    assert_same "by ID" one "$(cat "$SITE/.ddev/stub-db.txt")"
    wpb "$SITE" y restore
    assert_same "latest" three "$(cat "$SITE/.ddev/stub-db.txt")"
}

t_list_cleanup_and_rebuild() {
    new_site "${FUNCNAME[0]}"
    local newest out
    wpb "$SITE" "" plugins -n old
    sleep 1.1
    wpb "$SITE" "" plugins -n new; newest="$(last_id)"
    wpb "$SITE" "" db -n keepdb
    out="$(wpb "$SITE" "" list plugins)"
    grep -q old <<< "$out" && grep -q new <<< "$out" || fail "list is missing a backup"
    ! grep -q keepdb <<< "$out" || fail "list ignored the scope filter"
    wpb "$SITE" y cleanup plugins --keep 1
    assert_same "backups left after cleanup" 2 "$(index_count)"
    assert_same "archive left after cleanup" "$newest-files.tar.gz" \
        "$(cd "$SITE/.ddev/backups" && ls -- *-files.tar.gz)"
    echo "[]" > "$SITE/.ddev/backups/index.json"
    wpb "$SITE" "" rebuild
    assert_same "backups found by rebuild" 2 "$(index_count)"
}

# ---------------------------------------------------------------- running from a subdirectory
same_archive_from_subdirs() { # SCOPE
    local expected dir
    wpb "$SITE" "" "$1" -n root
    expected="$(members "$(last_id)")"
    for dir in wp-content/themes/mytheme wp-content/plugins .ddev; do
        wpb "$SITE/$dir" "" "$1" -n "from $(basename "$dir" | tr -d .)"
        assert_same "$1 archive made from $dir differs" "$expected" "$(members "$(last_id)")"
    done
}

t_subdir_archive_plugins()    { new_site "${FUNCNAME[0]}"; same_archive_from_subdirs plugins; }
t_subdir_archive_themes()     { new_site "${FUNCNAME[0]}"; same_archive_from_subdirs themes; }
t_subdir_archive_extensions() { new_site "${FUNCNAME[0]}"; same_archive_from_subdirs extensions; }
t_subdir_archive_full()       { new_site "${FUNCNAME[0]}"; same_archive_from_subdirs full; }

t_subdir_full_round_trip() {
    new_site "${FUNCNAME[0]}"
    round_trip full "$SITE/wp-content/themes/mytheme"
}

# Restore deletes the directory it is run from, then still has to import the DB.
t_restore_from_inside_deleted_directory() {
    new_site "${FUNCNAME[0]}"
    local before changed
    before="$(snapshot)"
    wpb "$SITE" "" plugins
    mutate_site
    changed="$(snapshot)"
    wpb "$SITE/wp-content/plugins/alpha" y restore plugins
    assert_restored plugins "$before" "$changed"
}

# ---------------------------------------------------------------- project check
# Run the script directly, without ddev setting DDEV_APPROOT.
direct() { # DIR ARGS...
    local dir="$1"
    shift
    assert_sandboxed
    (cd "$dir" && unset DDEV_APPROOT && PATH="$SUITE_TMP/bin:$PATH" "$WP_BACKUP" "$@" < /dev/null)
}

t_refuses_to_run_outside_a_project() {
    new_site "${FUNCNAME[0]}"
    local dir="$SUITE_TMP/${FUNCNAME[0]}/elsewhere" out
    mkdir "$dir"
    if out="$(direct "$dir" list 2>&1)"; then fail "ran outside a project"; fi
    grep -q 'not a DDEV project' <<< "$out" || fail "unclear message: $out"
    assert_same "files created outside a project" "" "$(ls -A "$dir")"
}

t_direct_run_from_project_root_works() {
    new_site "${FUNCNAME[0]}"
    direct "$SITE" plugins
    assert_same "backups made" 1 "$(index_count)"
}

t_full_restore_works_without_wp_content() {
    new_site "${FUNCNAME[0]}"
    local before
    before="$(snapshot)"
    wpb "$SITE" "" full
    rm -r "$SITE/wp-content"
    wpb "$SITE" y restore full
    assert_same "wiped site not restored" "$before" "$(snapshot)"
}

# ---------------------------------------------------------------- runner
tests=() pids=() failed=0
while read -r _ _ t; do [[ "$t" == t_* ]] && tests+=("$t"); done < <(declare -F)

echo "Testing $WP_BACKUP"
for t in "${tests[@]}"; do
    (set -euo pipefail; "$t") > "$SUITE_TMP/logs/$t" 2>&1 &
    pids+=($!)
done
for i in "${!tests[@]}"; do
    if wait "${pids[$i]}"; then
        echo "ok    ${tests[$i]}"
    else
        echo "FAIL  ${tests[$i]}"
        sed 's/^/      | /' "$SUITE_TMP/logs/${tests[$i]}"
        failed=$((failed + 1))
    fi
done
echo "$((${#tests[@]} - failed)) passed, $failed failed"
[ "$failed" -eq 0 ]
