#!/bin/sh
# A document may not run code or read images outside its directory, unless the
# inputter gets trusted=true. Every case leaves a file behind if its code runs.
set -eu

if ! command -v carve >/dev/null 2>&1 || ! command -v sile >/dev/null 2>&1; then
  echo "SKIP: carve and sile are both needed"
  exit 0
fi

work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT INT TERM
mkdir "$work_dir/doc"
cd "$work_dir/doc"
fence='```'
run='os.execute([[touch ran]])'

printf '%s=sile-lua\n%s\n%s\n' "$fence" "$run" "$fence" > raw-lua.crv
printf '%s=sile\n\\lua{%s}\n%s\n' "$fence" "$run" "$fence" > raw-sile.crv
printf 'a `%s`{=sile-lua} b\n' "$run" > raw-inline.crv
printf '{custom-style=lua}\n::: box\n%s\n:::\n' "$run" > style-div.crv
printf 'a [%s]{custom-style=lua} b\n' "$run" > style-span.crv
printf '%smarkdown\n`%s`{=sile-lua}\n%s\n' "$fence" "$run" "$fence" > fence-markdown.crv
printf '{.markdown render=true}\n%sjs\n`%s`{=sile-lua}\n%s\n' "$fence" "$run" "$fence" > fence-class.crv
printf '%sdjot\n`%s`{=sile-lua}\n%s\n' "$fence" "$run" "$fence" > fence-djot.crv

png=iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAADElEQVR4nGNgIB0AAAA0AAF2Xq7DAAAAAElFTkSuQmCC
printf '%s' "$png" | base64 -d > ../outside.png
cp ../outside.png inside.png
ln -s ../outside.png link.png

failed=0
fail () { echo "FAIL: $1"; failed=1; }

typeset_document () { # document, inputter options
  rm -f ran out.pdf
  sile -o out.pdf -u "inputters.carve$2" "$1" > log 2>&1 || { cat log; fail "$1 stopped the build"; }
}

for document in *.crv; do
  typeset_document "$document" ""
  test ! -e ran || fail "$document ran its code"
  typeset_document "$document" "[trusted=true]"
  test -e ran || fail "$document proves nothing: its code does not run when trusted"
done

for image in ../outside.png link.png "$work_dir/outside.png" missing.png diagram.dot; do
  printf '![alt](%s)\n' "$image" > image.crv
  typeset_document image.crv ""
  grep -qF "Carve image '$image'" log || fail "$image was not refused"
done
ln -s "$work_dir/doc/x.dot" dot-link.png
printf 'digraph{a->b}\n' > x.dot
printf '![alt](dot-link.png)\n' > image.crv
typeset_document image.crv ""
grep -qF "Carve image 'dot-link.png' starts a program" log || fail "a symlink to a .dot file was drawn"
printf '![alt](../outside.png)\n' > image.crv
typeset_document image.crv "[image_root=$work_dir]"
! grep -q "Carve image" log || fail "image_root did not allow the image"
typeset_document image.crv "[image_root=/]"
! grep -q "Carve image" log || fail "image_root did not allow the image"
mkdir sub && cp inside.png sub/pic.png && printf '![pic](pic.png)\n' > sub/chapter.crv
printf '![alt](inside.png)\n\n[x]{custom-style=em}\n\n{{ sub/chapter.crv }}\n' > image.crv
cd ..
typeset_document doc/image.crv ""
! grep -q "Carve " log || { cat log; fail "an image beside the document was refused"; }

test "$failed" -eq 0 || exit 1
echo "PASS: documents run no code and read no outside images"
