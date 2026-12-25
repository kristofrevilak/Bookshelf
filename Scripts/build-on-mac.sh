#!/bin/bash
# Builds and tests Bookshelf on this Mac, for when GitHub has no macOS runner free.
# Needs only Apple's Command Line Tools. Everything is written inside this folder:
#   build/Bookshelf.app   the app
#   build.log             what happened
#   trial/                a few PDFs from ~/Calibre Library, converted, to look at
#
#   --watch   afterwards, look for new commits on GitHub every 15 seconds and build those too.
#             Stops by itself after an hour, or with Ctrl-C.
set -uo pipefail
cd "$(dirname "$0")/.."
export BOOKSHELF_VERSION="${BOOKSHELF_VERSION:-0.6.1}"

# Without Xcode, Swift Testing sits in a place SwiftPM does not search.
flags=()
tools=/Library/Developer/CommandLineTools/Library/Developer
if [[ "$(xcode-select -p)" == *CommandLineTools* && -d "$tools/Frameworks/Testing.framework" ]]; then
    flags=(-Xswiftc -F -Xswiftc "$tools/Frameworks"
           -Xlinker -F -Xlinker "$tools/Frameworks"
           -Xlinker -rpath -Xlinker "$tools/Frameworks"
           -Xlinker -rpath -Xlinker "$tools/usr/lib")
fi

build() {
    echo "== commit $(git rev-parse --short HEAD) $(date)"
    swift --version 2>&1
    if ./Scripts/make-app.sh; then echo "== APP OK"; else echo "== APP FAILED"; return; fi
    if swift test ${flags[@]+"${flags[@]}"}; then echo "== TESTS OK"; else echo "== TESTS FAILED"; fi

    rm -rf trial; mkdir -p trial
    if swift build -c release --product bookshelf-convert; then
        convert="$(swift build -c release --show-bin-path)/bookshelf-convert"
        for name in Simulacra "Everyday Things" "Rituals" "CAPS LOCK"; do
            pdf="$(find "$HOME/Calibre Library" -name "*$name*.pdf" -print -quit)"
            [[ -n "$pdf" ]] || continue
            echo "== trial $name"
            time "$convert" "$pdf" "trial/$name.azw3"
        done
    fi
}

# PDFKit on macOS 28 logs two lines for every styled string.
run() { build 2>&1 | grep --line-buffered -v attributedStringScaled | tee build.log.partial; mv build.log.partial build.log; echo "== FINISHED"; }
run
[[ "${1:-}" == "--watch" ]] || exit 0

end=$((SECONDS + 3600))
echo "Waiting for new versions for up to an hour. Ctrl-C stops."
while (( SECONDS < end )); do
    sleep 15
    git fetch -q || continue
    if [[ "$(git rev-parse HEAD)" != "$(git rev-parse '@{u}')" ]]; then
        # Handed to a fresh copy, since the script itself may have changed.
        git merge -q --ff-only '@{u}' && exec "$0" --watch
    fi
done
