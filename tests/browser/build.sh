#!/usr/bin/env bash
# build.sh -- Build what run.js runs: the cases on Miser's VM for a web worker. The
# environment names, as absolute paths,
#
#   MISER    a checkout of egao1980/miser, branch cl-stack, after
#            make JIT=0 FFI=0 release && make wasm wasm-worker   (Emscripten 4.0.20)
#   ASDF     Miser's port of asdf.lisp (build/libraries/miser-asdf/ after
#            sbcl --script tools/libraries.lisp there)
#   SYSTEMS  a directory with the sources of this system's dependencies and of
#            js-bridge-backend-miser
#   WORK     a directory for what the build makes
#   SITE     a directory for its result
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
backend=$(cd "$here/../.." && pwd)
mkdir -p "$WORK/fasl" "$SITE"

wasm() { node "$MISER/build/miser.js" --control-stack-size 16 "$@"; }
logged() { "$@" > "$WORK/log.txt" 2>&1 || { tail -40 "$WORK/log.txt"; exit 1; }; }

if [[ ! -s "$WORK/asdf.tape" ]]; then
  logged wasm "$MISER/build/miser.mir" -e "(compile-file \"$ASDF\" :output-file \"$WORK/asdf.tape\")"
fi
logged wasm "$MISER/build/miser.mir" \
  -e "(push #p\"$MISER/build/modules/\" miser-ext:*module-directories*)" \
  -e "(defvar *systems* #p\"$SYSTEMS/\")" -e "(defvar *backend* #p\"$backend/\")" \
  -e "(defvar *fasls* #p\"$WORK/fasl/**/*.*\")" -e "(defvar *js-files* #p\"$WORK/js-files.txt\")" \
  -l "$WORK/asdf.tape" -l "$here/world.lisp" -l "$here/cases.lisp" \
  -e "(miser-exe:save-the-world \"$WORK/base.mir\" :exit t)"
logged wasm "$WORK/base.mir" -e "(miser-exe:save-the-world \"$SITE/cases.mir\"
  :keep-functions '(http-fetch-cases:start http-fetch-cases:entry) :level 3 :exit t)"
while read -r file; do cp "$file" "$SITE/"; done < "$WORK/js-files.txt"
cp "$MISER/build/miser-worker.js" "$MISER/build/miser-worker.wasm" "$here/worker.js" "$here/index.html" "$SITE/"
ls -l "$SITE"
