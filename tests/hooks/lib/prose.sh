# tests/hooks/lib/prose.sh
# Match a phrase in a hard-wrapped prose file wherever the line breaks fall (#259). Re-wrapping a
# paragraph, with no word changed, used to fail every check whose phrase then spanned two lines.
#   prose <file>          prints the file as one line: each line's indentation and trailing
#                         spaces dropped, lines joined with one space
#   <cmd> | flat          the same, for text on a pipe (a section cut out with sed)
# Use it for a multi-word phrase. A pattern anchored with ^ or $ (a heading, a table row, a
# frontmatter line) and a -c count of lines still need the file line by line.
flat() { awk '{ sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); printf "%s ", $0 } END { print "" }'; }
prose() { flat < "$1"; }
