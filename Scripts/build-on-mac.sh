#!/bin/bash
# Builds and tests Bookshelf on this Mac, for when GitHub has no macOS runner free.
# Needs only Apple's Command Line Tools. Everything is written inside this folder:
#   build/Bookshelf.app   the app
#   build.log             what happened
#   trial/                a few PDFs from ~/Calibre Library, converted, to look at
#
#   --watch   afterwards, look for new commits on GitHub every 15 seconds and build those too.
#             Stops by itself after an hour, or with Ctrl-C.
#   --install afterwards, replace /Applications/Bookshelf.app and open it — only if the app was
#             built and every test passed, bar the known ones below.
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

if [[ "${1:-}" == "--install" ]]; then
    # These two judge the tables of contents of whatever EPUBs are in the library, and some
    # publishers' are out of order. calibre's own conversions trip over them too.
    known='calibreNCXTreesHoldTheRules|ourNCXTreesHoldTheRules'
    failed="$(grep -oE '✘ Test [A-Za-z]+\(\)' build.log | sort -u | grep -vE "$known")"
    if ! grep -q '^== APP OK' build.log || ! grep -q 'Test run with' build.log || [[ -n "$failed" ]]; then
        echo "NOT INSTALLED - something failed. The app you have is unchanged."
        [[ -n "$failed" ]] && echo "$failed"
        exit 1
    fi
    osascript -e 'quit app "Bookshelf"' >/dev/null 2>&1
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x Bookshelf >/dev/null || break; sleep 1; done
    if pgrep -x Bookshelf >/dev/null; then echo "NOT INSTALLED - Bookshelf is still open. Quit it and try again."; exit 1; fi
    # Copied first and swapped after, so a failed copy never leaves you without an app.
    new=/Applications/.Bookshelf-new.app
    rm -rf "$new"
    ditto build/Bookshelf.app "$new" && rm -rf /Applications/Bookshelf.app && mv "$new" /Applications/Bookshelf.app \
        && open /Applications/Bookshelf.app && echo "INSTALLED Bookshelf $BOOKSHELF_VERSION"
    exit
fi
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
