#!/usr/bin/env bash
# Convert KiCad files saved by the nightly into the format stable KiCad opens, so the project
# can be handed out for design reviews.
#
# Usage: tools/to-stable.sh [--check] [PATH...]
#   --check  report what would change and verify it, but leave the files alone
#   PATH     only convert these files/directories (default: the whole repo)
#
# Any schematic, board, symbol library or footprint whose format is newer than stable KiCad's
# gets its version header lowered and is re-saved by stable kicad-cli. Stable refuses files that
# use nightly-only features (e.g. via stitch areas), so a failed re-save means "can't convert".
# To prove nothing was lost, the original and converted copies are both re-saved by the nightly
# and must come out byte-identical. Files are only written back when every check passes.
#
# Environment:
#   STABLE       flake ref for stable KiCad  (default: nixpkgs#kicad-small, i.e. your system's nixpkgs)
#   NIGHTLY_CLI  nightly kicad-cli           (default: kicad-cli on PATH)

set -euo pipefail

STABLE=${STABLE:-nixpkgs#kicad-small}
NIGHTLY_CLI=${NIGHTLY_CLI:-kicad-cli}

die() { printf 'to-stable: %b\n' "$*" >&2; exit 1; }

# Format version from a file's header, e.g. 20260326.
hdr_version() { { head -c 4096 "$1" | grep -m1 -o '(version [0-9]\+)' || true; } | tr -dc '0-9'; }

# resave CLI TREE FILE...: re-save each FILE (relative to TREE) in place with the given kicad-cli.
resave() {
    local cli=$1 tree=$2 f lib rc=0
    shift 2
    for f in "$@"; do
        case $f in
            *.kicad_sch) "$cli" sch upgrade --force "$tree/$f" ;;
            *.kicad_pcb) "$cli" pcb upgrade --force "$tree/$f" ;;
            *.kicad_sym) "$cli" sym upgrade --force "$tree/$f" ;;
            # fp upgrade only takes library folders, so give each footprint a scratch one
            *.kicad_mod) lib=$(mktemp -d "$work/fp.XXXX")/lib.pretty && mkdir "$lib" &&
                         cp "$tree/$f" "$lib/" && "$cli" fp upgrade --force "$lib" &&
                         cp "$lib/${f##*/}" "$tree/$f" ;;
        esac >"$work/log" 2>&1 || { echo "  FAILED: $f"; tail -n 3 "$work/log" | sed 's/^/    /'; rc=1; }
    done
    return $rc
}

check_only=0
paths=()
for arg in "$@"; do
    case $arg in
        --check) check_only=1 ;;
        -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
        -*) die "unknown option: $arg" ;;
        *) paths+=("$arg") ;;
    esac
done
(( ${#paths[@]} )) || paths=(":/")

command -v nix >/dev/null || die "nix not found"
command -v "$NIGHTLY_CLI" >/dev/null || die "$NIGHTLY_CLI not found"
root=$(git rev-parse --show-toplevel)

# Paths are resolved relative to where the script was run, listed relative to the repo root.
mapfile -d '' files < <(git ls-files --full-name -co --exclude-standard -z -- "${paths[@]}" |
                        grep -z -E '\.kicad_(sch|pcb|sym|mod)$' || true)
cd "$root"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export KICAD_CONFIG_HOME=$work/config   # keep kicad-cli out of ~/.config/kicad

echo "Getting stable KiCad ($STABLE)..."
stable_cli=$(nix build --no-link --print-out-paths "$STABLE" | head -n 1)/bin/kicad-cli
stable_ver=$("$stable_cli" version)
nightly_ver=$("$NIGHTLY_CLI" version)
[[ $stable_ver != *.99* ]] || die "$STABLE is a nightly ($stable_ver), not a stable release"
[[ $nightly_ver == *.99* ]] || die "$NIGHTLY_CLI is $nightly_ver; expected a nightly (x.99)"
echo "Stable $stable_ver, nightly $nightly_ver"

# Ask stable KiCad which format version it writes for each file type.
p=$work/probe
mkdir -p "$p/lib.pretty"
printf '(kicad_sch (version 20231120) (generator "eeschema") (paper "A4"))\n' > "$p/p.kicad_sch"
printf '(kicad_pcb (version 20240108) (generator "pcbnew"))\n' > "$p/p.kicad_pcb"
printf '(kicad_symbol_lib (version 20231120) (generator "kicad_symbol_editor"))\n' > "$p/p.kicad_sym"
printf '(footprint "p" (version 20240108) (generator "pcbnew") (layer "F.Cu"))\n' > "$p/lib.pretty/p.kicad_mod"
resave "$stable_cli" "$p" p.kicad_sch p.kicad_pcb p.kicad_sym lib.pretty/p.kicad_mod ||
    die "stable kicad-cli failed on a blank file"
declare -A target=(
    [sch]=$(hdr_version "$p/p.kicad_sch")
    [pcb]=$(hdr_version "$p/p.kicad_pcb")
    [sym]=$(hdr_version "$p/p.kicad_sym")
    [mod]=$(hdr_version "$p/lib.pretty/p.kicad_mod")
)
stable_gen=$(grep -m1 -o '(generator_version "[^"]*")' "$p/p.kicad_sch")

todo=()
for f in "${files[@]}"; do
    [[ -f $f ]] || continue
    v=$(hdr_version "$f")
    [[ -n $v ]] || { echo "Skipping $f (no version header)"; continue; }
    if (( v > ${target[${f##*.kicad_}]} )); then todo+=("$f"); fi
done

if (( ${#todo[@]} == 0 )); then
    echo "All ${#files[@]} KiCad files already open in stable KiCad $stable_ver."
    exit 0
fi

echo "Needs converting:"
for f in "${todo[@]}"; do
    printf '  %-55s %s -> %s\n' "$f" "$(hdr_version "$f")" "${target[${f##*.kicad_}]}"
done

if (( ! check_only )); then
    dirty=$(git status --porcelain -- "${todo[@]}")
    [[ -z $dirty ]] || die "commit or stash these first, so the conversion can be undone with git:\n$dirty"
fi

# Stage every KiCad file (not just the ones being converted) so hierarchical sheets resolve.
mapfile -d '' kicad_all < <(git ls-files -co --exclude-standard -z |
                            grep -z -E '\.kicad_[a-z]+$|(^|/)(fp|sym)-lib-table$' || true)
for f in "${kicad_all[@]}"; do
    if [[ -f $f ]]; then install -D -m 644 "$f" "$work/conv/$f"; fi
done
cp -a "$work/conv" "$work/orig"

echo "Re-saving with stable KiCad..."
for f in "${todo[@]}"; do
    sed -i "0,/(version [0-9]\+)/s//(version ${target[${f##*.kicad_}]})/" "$work/conv/$f"
done
resave "$stable_cli" "$work/conv" "${todo[@]}" ||
    die "stable KiCad can't load the file(s) above. They probably use nightly-only features" \
        "(e.g. via stitch areas). Nothing was changed."
for f in "${todo[@]}"; do
    grep -q -F "$stable_gen" "$work/conv/$f" || die "stable KiCad didn't re-save $f. Nothing was changed."
done

echo "Checking nothing was lost..."
cp -a "$work/conv" "$work/check"
resave "$NIGHTLY_CLI" "$work/orig" "${todo[@]}" || die "the nightly can't re-save the originals"
resave "$NIGHTLY_CLI" "$work/check" "${todo[@]}" || die "the nightly can't re-open the converted files"
lost=0
for f in "${todo[@]}"; do
    cmp -s "$work/orig/$f" "$work/check/$f" && continue
    echo "  CHANGED: $f"
    diff -u "$work/orig/$f" "$work/check/$f" | head -n 20 | sed 's/^/    /'
    lost=1
done
(( lost == 0 )) || die "converting would drop or change the content above. Nothing was changed."

if (( check_only )); then
    echo "OK: ${#todo[@]} file(s) convert without losing anything. Run without --check to apply."
    exit 0
fi

for f in "${todo[@]}"; do
    cp "$work/conv/$f" "$f"
done
echo "Converted ${#todo[@]} file(s) for stable KiCad $stable_ver. Review with 'git diff --stat', then commit."
echo "The nightly still opens them; each file goes back to the nightly format the next time you save it."
