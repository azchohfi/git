#!/bin/sh

test_description='attribute lookups from several threads

Looks up the same attributes for every path of a tree with nested
.gitattributes files and macros, first from one thread and then from
several threads at once, and checks that every lookup gives the same
answer.
'

. ./test-lib.sh

if ! test_have_prereq PTHREADS
then
	skip_all='attribute thread tests require pthreads'
	test_done
fi

test_expect_success 'setup a tree with nested attributes' '
	cat >.gitattributes <<-\EOF &&
	[attr]mybinary -diff -text myattr=bin
	*.c text eol=lf myattr=c
	*.bin mybinary
	*.sh text eol=lf
	docs/** myattr=docs
	*.txt -ident
	EOF
	for d in $(test_seq 1 12)
	do
		for s in $(test_seq 1 4)
		do
			mkdir -p d$d/s$s &&
			for f in a.c b.txt c.bin d.sh e
			do
				echo "$d $s $f" >d$d/s$s/$f || return 1
			done || return 1
		done &&
		case $((d % 3)) in
		0) printf "*.txt text eol=crlf myattr=txt$d\n*.c -text\n" >d$d/.gitattributes ;;
		1) printf "e mybinary myattr=e$d\n*.sh -text\n" >d$d/.gitattributes ;;
		esac &&
		if test $((d % 2)) = 0
		then
			printf "a.c myattr=deep$d ident\n*.bin !myattr\n" >d$d/s2/.gitattributes
		fi || return 1
	done &&
	mkdir -p docs/x/y &&
	echo doc >docs/x/y/z.txt &&
	git add . &&
	git commit -q -m tree &&

	# Make the work tree disagree with the index, so that reading
	# attributes from the wrong one gives different answers.
	echo "e myattr=worktree" >>d1/.gitattributes &&
	echo "*.c myattr=worktree" >d4/s2/.gitattributes &&
	git check-attr myattr d1/s1/e >worktree &&
	git check-attr --cached myattr d1/s1/e >index &&
	! test_cmp worktree index &&
	git ls-files >paths &&
	echo nonexistent/a.c >>paths &&
	echo d3/s9/new.txt >>paths &&
	test_line_count -gt 250 paths
'

test_expect_success 'one attr_check per thread, attributes from the work tree' '
	test-tool attr-threads \
		text eol diff ident myattr crlf <paths >out &&
	grep "mismatches 0" out
'

test_expect_success 'one attr_check per thread, attributes from the index' '
	test-tool attr-threads --checkout \
		text eol diff ident myattr crlf <paths >out &&
	grep "mismatches 0" out
'

test_expect_success 'one attr_check per thread, cold start' '
	test-tool attr-threads --cold \
		text eol diff ident myattr crlf <paths >out &&
	grep "mismatches 0" out
'

test_expect_success 'one attr_check per thread, cold start, from the index' '
	test-tool attr-threads --cold --checkout \
		text eol diff ident myattr crlf <paths >out &&
	grep "mismatches 0" out
'

test_expect_success 'one attr_check per thread, in a sparse checkout' '
	test_config core.sparseCheckout true &&
	mkdir -p .git/info &&
	echo "/*" >.git/info/sparse-checkout &&
	test_when_finished "rm .git/info/sparse-checkout" &&
	test-tool attr-threads --cold --checkout \
		text eol diff ident myattr crlf <paths >out &&
	grep "mismatches 0" out
'


test_done
