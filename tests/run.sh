#!/bin/bash
# Regression tests for wp-backup. Needs jq; does not need Docker or a real site.
#
#   tests/run.sh                                  # test ../wp-backup
#   WP_BACKUP=/path/to/other/wp-backup tests/run.sh
#
# Each t_* function runs in parallel, in its own fake project under a temp
# directory, with a stub `ddev` first in PATH. A text file stands in for the DB.
#
# known_* functions check the correct behaviour of something wp-backup still gets
# wrong. They are reported as KNOWN and don't fail the run. Once the defect is
# fixed they do fail it: rename the function to t_*.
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
#
# STUB_FAIL      fail this command (export-db or import-db)
# STUB_BAD_DUMP  if set, export-db succeeds but writes a file that is not gzip
#
# import-db first records the site's files, in files-at-import next to the site.
set -euo pipefail
root="$(/bin/pwd -P 2>/dev/null)" || { echo "stub ddev: error determining the current directory" >&2; exit 1; }
while [ ! -f "$root/.ddev/config.yaml" ]; do
    [ "$root" != "/" ] || { echo "stub ddev: could not find a project" >&2; exit 1; }
    root="$(dirname "$root")"
done
if [ "${STUB_FAIL:-}" = "$1" ]; then echo "stub ddev: forced failure of $1" >&2; exit 1; fi
case "$*" in
    "export-db --gzip -f "*)
        if [ -n "${STUB_BAD_DUMP:-}" ]; then echo "not gzip" > "$4"; else gzip -c "$root/.ddev/stub-db.txt" > "$4"; fi ;;
    "import-db --file="*)
        (cd "$root" && find . -path ./.ddev -prune -o -type f -print | sort) > "$root/../files-at-import"
        gzip -dc "${2#--file=}" > "$root/.ddev/stub-db.txt" ;;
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

# run COMMAND... : for commands that may fail. Sets RC and OUT (stdout and stderr).
run() {
    assert_sandboxed
    RC=0
    OUT="$("$@" 2>&1)" || RC=$?
    echo "exit $RC: $OUT"
}
says() { grep -qF -- "$1" <<< "$OUT" || fail "output does not say '$1'"; }
not_says() { ! grep -qF -- "$1" <<< "$OUT" || fail "output says '$1'"; }

# Give the rest of this test a PATH without the named commands.
hide_tools() { # NAME...
    local dir="$SUITE_TMP/${FUNCNAME[1]}/path" name skip=()
    for name in "$@"; do skip+=(! -name "$name"); done
    mkdir -p "$dir"
    find /usr/bin/ -mindepth 1 -maxdepth 1 "${skip[@]}" -exec ln -s -t "$dir" {} +
    PATH="$dir"
    for name in "$@"; do ! command -v "$name" || fail "$name is still in PATH"; done
}

# Make small backups with these exact IDs, so tests can choose their dates.
seed_backups() { # ID...
    local dir="$SITE/.ddev/backups" id
    mkdir -p "$dir"
    for id in "$@"; do
        gzip -c "$SITE/.ddev/stub-db.txt" > "$dir/$id-db.sql.gz"
        [[ "$id" == db-* ]] || tar -czf "$dir/$id-files.tar.gz" -C "$SITE" wp-content/index.php
    done
    wpb "$SITE" "" rebuild
}

# Exactly these backups remain, both in the index and as files.
assert_backups() { # LABEL ID...
    local label="$1" id files=(index.json)
    shift
    for id in "$@"; do
        files+=("$id-db.sql.gz")
        [[ "$id" == db-* ]] || files+=("$id-files.tar.gz")
    done
    assert_same "$label: files" "$(printf '%s\n' "${files[@]}" | sort)" "$(backup_files | sort)"
    assert_same "$label: index" "$([ $# -eq 0 ] || printf '%s\n' "$@" | sort)" \
        "$(jq -r '.[].id' "$SITE/.ddev/backups/index.json" | sort)"
}

backup_files() { (cd "$SITE/.ddev/backups" && ls); }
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
    [ "$2" = "$3" ] || { diff <(echo "$2") <(echo "$3") || true; fail "$1"; }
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
    assert_no_staging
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

# ---------------------------------------------------------------- choosing a backup to restore
assert_restore_picks() { # ID ARGS...
    local id="$1"
    shift
    run wpb "$SITE" n restore "$@"
    assert_same "restore $*" "$id" "$(sed -n '1s/.* //p' <<< "$OUT")"
}

t_restore_priority() {
    new_site "${FUNCNAME[0]}"
    local plugins_a=plugins-20260101-000001-a themes_a=themes-20260101-000002-a \
        plugins_b=plugins-20260101-000003-b db_c=db-20260101-000004-c
    seed_backups "$plugins_a" "$themes_a" "$plugins_b" "$db_c"
    assert_restore_picks "$plugins_a" -i "$plugins_a"
    assert_restore_picks "$plugins_a" themes -n b -i "$plugins_a"
    assert_restore_picks "$plugins_a" plugins -n a
    assert_restore_picks "$themes_a" -n a
    assert_restore_picks "$plugins_b" plugins
    assert_restore_picks "$db_c"
}

t_restore_without_a_match_changes_nothing() {
    new_site "${FUNCNAME[0]}"
    seed_backups plugins-20260101-000001-a themes-20260101-000002-b
    local before args
    before="$(snapshot)"
    for args in "-i nope" "themes -n a" "-n nope" "full"; do
        # shellcheck disable=SC2086 # split into arguments on purpose
        run wpb "$SITE" y restore $args
        assert_same "restore $args: exit code" 1 "$RC"
        says "No matching backup found"
    done
    assert_same "site changed" "$before" "$(snapshot)"
}

# ---------------------------------------------------------------- cleanup
t_cleanup_by_scope_name_and_all() {
    new_site "${FUNCNAME[0]}"
    local before p1=plugins-20260101-000001-a p2=plugins-20260101-000002-b \
        t1=themes-20260101-000003-a t2=themes-20260101-000004-c d1=db-20260101-000005-d
    before="$(snapshot)"
    seed_backups "$p1" "$p2" "$t1" "$t2" "$d1"
    wpb "$SITE" n cleanup
    wpb "$SITE" n cleanup plugins
    wpb "$SITE" n cleanup themes --keep 1
    assert_backups "declined" "$p1" "$p2" "$t1" "$t2" "$d1"
    wpb "$SITE" y cleanup a
    assert_backups "by name" "$p2" "$t2" "$d1"
    wpb "$SITE" y cleanup plugins
    assert_backups "by scope" "$t2" "$d1"
    wpb "$SITE" y cleanup
    assert_backups "all"
    assert_same "cleanup changed the site" "$before" "$(snapshot)"
}

t_cleanup_db_scope() {
    new_site "${FUNCNAME[0]}"
    local plugins
    wpb "$SITE" "" plugins; plugins="$(last_id)"
    wpb "$SITE" "" db -n one
    wpb "$SITE" "" db -n two
    wpb "$SITE" y cleanup db
    assert_backups "db scope" "$plugins"
}

# rebuild records `files: null` for db backups, which cleanup must not misread.
t_cleanup_of_db_backups_works_after_rebuild() {
    new_site "${FUNCNAME[0]}"
    local d1=db-20260101-000001-a d2=db-20260101-000002-b d3=db-20260101-000003-c p1=plugins-20260101-000004-a
    seed_backups "$d1" "$d2" "$d3" "$p1"
    run wpb "$SITE" y cleanup db --keep 1
    assert_backups "keep 1" "$d3" "$p1"
    run wpb "$SITE" y cleanup db
    assert_backups "whole scope" "$p1"
}

t_cleanup_keep_across_scopes() {
    new_site "${FUNCNAME[0]}"
    local p1=plugins-20260101-000001-a p2=plugins-20260101-000002-b p3=plugins-20260101-000003-c \
        f1=full-20260101-000004-a f2=full-20260101-000005-b d1=db-20260101-000006-a
    seed_backups "$p1" "$p2" "$p3" "$f1" "$f2" "$d1"
    run wpb "$SITE" y cleanup --keep 5
    says "No backups to delete"
    assert_backups "keep 5" "$p1" "$p2" "$p3" "$f1" "$f2" "$d1"
    wpb "$SITE" y cleanup --keep 1
    assert_backups "keep 1" "$p3" "$f2" "$d1"
}

t_cleanup_mistakes_delete_nothing() {
    new_site "${FUNCNAME[0]}"
    local args
    seed_backups plugins-20260101-000001-a
    for args in "--keep x" "a --keep 1" "nope" "themes --keep 1"; do
        # shellcheck disable=SC2086 # split into arguments on purpose
        run wpb "$SITE" y cleanup $args
        assert_same "cleanup $args: exit code" 1 "$RC"
        assert_backups "cleanup $args" plugins-20260101-000001-a
    done
}

# ---------------------------------------------------------------- list, rebuild and commands
t_list_drops_entries_with_missing_files() {
    new_site "${FUNCNAME[0]}"
    seed_backups plugins-20260101-000001-gone themes-20260101-000002-here
    rm "${SITE:?}/.ddev/backups/plugins-20260101-000001-gone-files.tar.gz"
    run wpb "$SITE" "" list
    assert_same "exit code" 0 "$RC"
    says here
    not_says gone
    assert_same "index entries" 1 "$(index_count)"
}

t_list_with_nothing_to_show() {
    new_site "${FUNCNAME[0]}"
    run wpb "$SITE" "" list
    assert_same "empty: exit code" 0 "$RC"
    says "No backups found"
    seed_backups plugins-20260101-000001-a
    run wpb "$SITE" "" list themes
    assert_same "no match: exit code" 0 "$RC"
    says "No backups found"
}

t_rebuild_matches_the_original_index() {
    new_site "${FUNCNAME[0]}"
    local scope before entries='sort_by(.id) | map({id, scope, name, db})'
    for scope in db plugins themes extensions full; do wpb "$SITE" "" "$scope" -n "my-$scope"; done
    wpb "$SITE" "" db
    before="$(jq "$entries" "$SITE/.ddev/backups/index.json")"
    rm "${SITE:?}/.ddev/backups/index.json"
    wpb "$SITE" "" rebuild
    assert_same "index entries" "$before" "$(jq "$entries" "$SITE/.ddev/backups/index.json")"
}

t_backup_names() {
    new_site "${FUNCNAME[0]}"
    wpb "$SITE" "" plugins -n "Before Update!"
    [[ "$(last_id)" == plugins-*-before_update ]] || fail "-n gave $(last_id)"
    wpb "$SITE" "" themes --name before-update
    [[ "$(last_id)" == themes-*-before-update ]] || fail "--name gave $(last_id)"
    wpb "$SITE" "" -n first
    [[ "$(last_id)" == full-*-first ]] || fail "-n without a scope gave $(last_id)"
}

t_help_and_invalid_commands_create_nothing() {
    new_site "${FUNCNAME[0]}"
    local args
    for args in -h --help "list --help" "restore --help" "cleanup --help" "rebuild --help"; do
        # shellcheck disable=SC2086 # split into arguments on purpose
        run wpb "$SITE" y $args
        assert_same "$args: exit code" 0 "$RC"
        says "Usage:"
    done
    run wpb "$SITE" y nope
    assert_same "invalid command: exit code" 1 "$RC"
    says "Invalid scope or command 'nope'"
    assert_backups "after help and mistakes"
}

# ---------------------------------------------------------------- failures
assert_backup_fails_cleanly() {
    local scope
    for scope in db plugins full; do
        run wpb "$SITE" "" "$scope"
        assert_same "$scope: exit code" 1 "$RC"
        not_says "Backup created"
        assert_same "$scope: files left behind" index.json "$(backup_files)"
        assert_same "$scope: index entries" 0 "$(index_count)"
    done
}

t_failed_export_leaves_nothing() {
    new_site "${FUNCNAME[0]}"
    export STUB_FAIL=export-db
    assert_backup_fails_cleanly
    says "Database backup failed"
}

t_corrupt_dump_is_rejected() {
    new_site "${FUNCNAME[0]}"
    export STUB_BAD_DUMP=1
    assert_backup_fails_cleanly
    says "Backup verification failed"
}

t_failed_import_is_reported() {
    new_site "${FUNCNAME[0]}"
    local scope
    export STUB_FAIL=import-db
    for scope in db plugins; do
        wpb "$SITE" "" "$scope"
        run wpb "$SITE" y restore "$scope"
        assert_same "$scope: exit code" 1 "$RC"
        says "Database import failed"
        not_says "Restore complete"
    done
    says "The files were restored"
    says "To try again: ddev import-db --file="
}

# ---------------------------------------------------------------- missing tools
t_round_trip_plugins_without_pv_or_pigz() { new_site "${FUNCNAME[0]}"; hide_tools pv pigz; round_trip plugins; }
t_round_trip_full_without_pv_or_pigz()    { new_site "${FUNCNAME[0]}"; hide_tools pv pigz; round_trip full; }

t_missing_jq_is_reported() {
    new_site "${FUNCNAME[0]}"
    hide_tools jq
    run wpb "$SITE" "" plugins
    assert_same "exit code" 1 "$RC"
    says "jq is required"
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

# ---------------------------------------------------------------- what a restore must preserve
plugin_files() { snapshot | grep -F ./wp-content/plugins; }
archive() { echo "$SITE/.ddev/backups/$(last_id)-files.tar.gz"; }
dump() { echo "$SITE/.ddev/backups/$(last_id)-db.sql.gz"; }

# Modes and link targets, which snapshot does not cover.
modes_and_links() { # DIR
    (cd "$SITE" && find "$1" -mindepth 1 -path ./.ddev -prune -o -printf '%p %M %l\n' | sort)
}

t_restore_keeps_modes_and_symlinks() {
    local scope dir before
    for scope in plugins full; do
        new_site "${FUNCNAME[0]}/$scope"
        dir=.
        [ "$scope" = full ] || dir=./wp-content/plugins
        chmod 750 "$SITE/wp-content/plugins/alpha"
        chmod 755 "$SITE/wp-content/plugins/alpha/alpha.php"
        chmod 600 "$SITE/wp-config.php"
        ln -s alpha.php "$SITE/wp-content/plugins/alpha/link.php"
        ln -s no-such-target "$SITE/broken-link"
        before="$(modes_and_links "$dir")"
        wpb "$SITE" "" "$scope"
        mutate_site
        chmod 700 "$SITE/wp-content/plugins/alpha"
        chmod 644 "$SITE/wp-content/plugins/alpha/alpha.php" "$SITE/wp-config.php"
        rm "$SITE/wp-content/plugins/alpha/link.php"
        ln -sfn another-target "$SITE/broken-link"
        wpb "$SITE" y restore "$scope"
        assert_same "$scope: modes or links" "$before" "$(modes_and_links "$dir")"
    done
}

t_extensions_restore_removes_mu_plugins_missing_from_the_archive() {
    new_site "${FUNCNAME[0]}"
    wpb "$SITE" "" extensions
    tar -czf "$(archive)" -C "$SITE" wp-content/plugins wp-content/themes wp-content/index.php
    wpb "$SITE" y restore extensions
    [ ! -e "$SITE/wp-content/mu-plugins" ] || fail "mu-plugins was kept"
    [ ! -e "$SITE/wp-content/object-cache.php" ] || fail "a drop-in was kept"
    [ -f "$SITE/wp-content/plugins/alpha/alpha.php" ] || fail "plugins were not restored"
}

t_scoped_restore_works_without_wp_content() {
    new_site "${FUNCNAME[0]}"
    local before
    before="$(plugin_files)"
    wpb "$SITE" "" plugins
    rm -r "${SITE:?}/wp-content"
    wpb "$SITE" y restore plugins
    assert_same "plugins not restored" "$before" "$(plugin_files)"
}

t_import_starts_after_the_files_are_restored() {
    new_site "${FUNCNAME[0]}"
    # Large enough that extraction would still be running if they overlapped.
    head -c 20000000 /dev/urandom > "$SITE/wp-content/plugins/beta/big.bin"
    wpb "$SITE" "" full
    mutate_site
    wpb "$SITE" y restore full
    assert_same "files at import" "$(cd "$SITE" && find . -path ./.ddev -prune -o -type f -print | sort)" \
        "$(cat "$SITE/../files-at-import")"
}

# ---------------------------------------------------------------- backups that cannot be restored
# The site is changed after the backup, so anything a restore replaces would show.
backup_then_change() { # SCOPE
    wpb "$SITE" "" "$1"
    mutate_site
}

assert_restore_refused() { # SCOPE MESSAGE
    local before
    before="$(snapshot)"
    run wpb "$SITE" y restore "$1"
    assert_same "$1: exit code" 1 "$RC"
    says "$2"
    says "Nothing was changed"
    not_says "Restore complete"
    assert_same "$1: site changed" "$before" "$(snapshot)"
    [ ! -e "$SITE/../files-at-import" ] || fail "$1: the database was imported"
    assert_no_staging
}

assert_no_staging() { ! backup_files | grep -F restore. || fail "staging directory left behind"; }

t_restore_refuses_a_missing_archive() {
    local scope
    for scope in plugins full; do
        new_site "${FUNCNAME[0]}/$scope"
        backup_then_change "$scope"
        rm "$(archive)"
        assert_restore_refused "$scope" "$(basename "$(archive)") is missing"
        not_says "This will" # the warning before the prompt
    done
}

t_restore_refuses_a_missing_dump() {
    new_site "${FUNCNAME[0]}"
    local scope
    for scope in db plugins; do
        wpb "$SITE" "" "$scope"
        rm "$(dump)"
        assert_restore_refused "$scope" "$(basename "$(dump)") is missing"
        not_says "This will"
    done
}

t_restore_refuses_a_damaged_dump() {
    new_site "${FUNCNAME[0]}"
    backup_then_change plugins
    truncate -s 20 "$(dump)"
    assert_restore_refused plugins "$(basename "$(dump)") is damaged"
    not_says "This will"
    : > "$(dump)"
    assert_restore_refused plugins "$(basename "$(dump)") is damaged"
}

t_restore_refuses_an_unknown_scope() {
    new_site "${FUNCNAME[0]}"
    backup_then_change plugins
    sed -i 's/"scope": "plugins"/"scope": "uploads"/' "$SITE/.ddev/backups/index.json"
    assert_restore_refused uploads "unknown scope 'uploads'"
    not_says "This will"
}

t_restore_refuses_a_truncated_archive() {
    local scope
    for scope in plugins full; do
        new_site "${FUNCNAME[0]}/$scope"
        head -c 300000 /dev/urandom > "$SITE/wp-content/plugins/beta/big.bin"
        backup_then_change "$scope"
        truncate -s 100000 "$(archive)"
        assert_restore_refused "$scope" "Could not extract $(basename "$(archive)")"
    done
}

# What a failed backup of a missing directory leaves: a valid archive of nothing.
t_restore_refuses_an_archive_without_the_scopes_files() {
    local scope
    for scope in plugins extensions full; do
        new_site "${FUNCNAME[0]}/$scope"
        backup_then_change "$scope"
        tar -czf "$(archive)" -T /dev/null
        assert_restore_refused "$scope" "has no files for scope '$scope'"
    done
}

# Put a wrapper for TOOL first in PATH. It runs CODE, then the real tool.
wrap_tool() { # TOOL CODE
    local dir="$SITE/../path"
    mkdir -p "$dir"
    printf '#!/bin/bash\n%s\nexec %q "$@"\n' "$2" "$(command -v "$1")" > "$dir/$1"
    chmod +x "$dir/$1"
    PATH="$dir:$PATH"
}

# TERM, because bash ignores INT in the background jobs this suite runs in.
t_killed_during_extraction_changes_nothing() {
    new_site "${FUNCNAME[0]}"
    backup_then_change full
    # shellcheck disable=SC2016 # expanded by the wrapper
    wrap_tool tar '[[ "$1" != -x* ]] || { kill -TERM "$PPID"; sleep 0.2; }'
    assert_restore_refused full "Restore cancelled"
}

# A second Ctrl-C, or the terminal closing, reaches both wp-backup and the rm
# that is cleaning up.
t_second_signal_does_not_stop_the_cleanup() {
    new_site "${FUNCNAME[0]}"
    backup_then_change full
    # shellcheck disable=SC2016 # expanded by the wrapper
    wrap_tool tar '[[ "$1" != -x* ]] || { kill -TERM "$PPID"; sleep 0.2; }'
    # shellcheck disable=SC2016 # expanded by the wrapper
    wrap_tool rm 'kill -HUP "$PPID" "$$"'
    assert_restore_refused full "Restore cancelled"
}

t_killed_during_the_swap_still_finishes() {
    new_site "${FUNCNAME[0]}"
    local before changed
    before="$(snapshot)"
    backup_then_change plugins
    changed="$(snapshot)"
    # shellcheck disable=SC2016 # expanded by the wrapper
    wrap_tool mv 'kill -TERM "$PPID"'
    wpb "$SITE" y restore plugins
    assert_restored plugins "$before" "$changed"
    assert_no_staging
}

t_failed_swap_keeps_the_previous_files() {
    new_site "${FUNCNAME[0]}"
    local before stage
    backup_then_change plugins
    before="$(cd "$SITE" && find wp-content/plugins -type f -exec md5sum {} \; | sort)"
    # shellcheck disable=SC2016 # expanded by the wrapper
    wrap_tool mv '[[ "$*" != */new/* ]] || exit 1'
    run wpb "$SITE" y restore plugins
    assert_same "exit code" 1 "$RC"
    says "Restore stopped while replacing files"
    [ ! -e "$SITE/../files-at-import" ] || fail "the database was imported"
    stage="$(sed -n 's/^  Your previous files: //p' <<< "$OUT")"
    assert_same "previous files" "$before" "$(cd "$stage" && find wp-content/plugins -type f -exec md5sum {} \; | sort)"
}

t_full_restore_ignores_ddev_dir_in_the_archive() {
    new_site "${FUNCNAME[0]}"
    wpb "$SITE" "" full
    tar -czf "$SITE/../with-ddev.tar.gz" -C "$SITE" --exclude=./.ddev/backups .
    mv "$SITE/../with-ddev.tar.gz" "$(archive)"
    echo "name: current" > "$SITE/.ddev/config.yaml"
    wpb "$SITE" y restore full
    assert_same "config.yaml" "name: current" "$(cat "$SITE/.ddev/config.yaml")"
    [ ! -e "$SITE/.ddev/.ddev" ] || fail ".ddev was nested"
}

# ---------------------------------------------------------------- known defects
known_failed_backup_leaves_no_archive() {
    new_site "${FUNCNAME[0]}"
    chmod 000 "$SITE/wp-content/plugins/alpha/alpha.php" # tar cannot read it (unless run as root)
    run wpb "$SITE" "" plugins
    [ "$RC" -ne 0 ]
    assert_same "archive left behind" "" "$(backup_files | grep -F -- -files.tar.gz || true)"
}

known_extensions_backup_works_without_mu_plugins() {
    new_site "${FUNCNAME[0]}"
    rm -r "${SITE:?}/wp-content/mu-plugins"
    run wpb "$SITE" "" extensions
    assert_same "exit code" 0 "$RC"
}

# ---------------------------------------------------------------- runner
tests=() pids=() failed=0 known=0
while read -r _ _ t; do [[ "$t" == t_* || "$t" == known_* ]] && tests+=("$t"); done < <(declare -F)

echo "Testing $WP_BACKUP"
for t in "${tests[@]}"; do
    (set -euo pipefail; "$t") > "$SUITE_TMP/logs/$t" 2>&1 &
    pids+=($!)
done
for i in "${!tests[@]}"; do
    t="${tests[$i]}" log="$SUITE_TMP/logs/${tests[$i]}" problem=""
    if wait "${pids[$i]}"; then
        [[ "$t" != known_* ]] || problem="this defect is now fixed: rename the test to t_${t#known_}"
    elif [[ "$t" != known_* ]]; then
        problem="see its output:"
    elif ! grep -q '^FAIL: ' "$log"; then
        problem="stopped before its check:"
    else
        known=$((known + 1))
        echo "KNOWN $t ($(sed -n 's/^FAIL: //p' "$log"))"
        continue
    fi
    if [ -z "$problem" ]; then
        echo "ok    $t"
    else
        echo "FAIL  $t: $problem"
        sed 's/^/      | /' "$log"
        failed=$((failed + 1))
    fi
done
echo "$((${#tests[@]} - failed - known)) passed, $known known defects, $failed failed"
[ "$failed" -eq 0 ]
