#!/usr/bin/env bash
# =============================================================================
#  Codexion tester - follows the official correction sheet section by section
#  Usage (from the project root):   bash codexion_tester.sh
#  Options (environment variables):
#     RUNS=5 bash codexion_tester.sh            # repeat each timing case 5 times (default 3)
#     SKIP_SANITIZERS=1 bash codexion_tester.sh # skip the leak / data-race checks
# =============================================================================

RUNS=${RUNS:-3}
SKIP_SANITIZERS=${SKIP_SANITIZERS:-0}
PROJECT_DIR=$(pwd)
WORK=$(mktemp -d /tmp/codexion_test.XXXXXX)
LOGDIR="$WORK/logs"
mkdir -p "$LOGDIR"

if [ -t 1 ]; then G='\033[32m'; R='\033[31m'; Y='\033[33m'; B='\033[34m'; Z='\033[0m'; else G=''; R=''; Y=''; B=''; Z=''; fi
OKS=0; KOS=0; WARNS=0; SKIPS=0
ok()   { printf "  ${G}[OK]${Z}   %s\n" "$1"; OKS=$((OKS+1)); }
ko()   { printf "  ${R}[KO]${Z}   %s\n" "$1"; KOS=$((KOS+1)); }
warn() { printf "  ${Y}[WARN]${Z} %s\n" "$1"; WARNS=$((WARNS+1)); }
skip() { printf "  ${B}[SKIP]${Z} %s\n" "$1"; SKIPS=$((SKIPS+1)); }
info() { printf "         %s\n" "$1"; }
title(){ printf "\n${B}== %s ==${Z}\n" "$1"; }

# ---- copy the project so nothing is written into the real folder -----------
tar --exclude=.git -cf - . 2>/dev/null | tar -xf - -C "$WORK"
cd "$WORK" || exit 1
# Windows line endings in the Makefile would break make on Linux
sed -i 's/\r$//' Makefile 2>/dev/null

# =============================================================================
#  Log validator: checks one run's output against the sheet's rules
#  args: file n burnout compile debug refactor cooldown
#  prints "ERR ..." lines, then "COUNT id n" lines and maybe "BURN id time delay"
# =============================================================================
validate() {
awk -v n="$2" -v tb="$3" -v tc="$4" -v td="$5" -v tr="$6" -v cd="$7" '
BEGIN { errs = 0; burned = 0; lastt = -1 }
function err(m) { if (errs < 15) print "ERR " m; errs++ }
{
	if ($0 !~ /^[0-9]+ [0-9]+ (has taken a dongle|is compiling|is debugging|is refactoring|burned out)$/) {
		err("line " NR " badly formatted or interleaved: \"" $0 "\""); next
	}
	t = $1 + 0; x = $2 + 0; msg = $0; sub(/^[0-9]+ [0-9]+ /, "", msg)
	if (x < 1 || x > n) { err("line " NR ": coder id " x " out of range"); next }
	if (burned) err("line " NR " printed AFTER the burnout line: \"" $0 "\"")
	if (t < lastt) err("line " NR ": timestamp goes backwards")
	lastt = t
	l = x - 1; r = x % n
	if (msg == "has taken a dongle") {
		takes[x]++
		if (takes[x] == 1) take1[x] = t
		if (takes[x] > 2) err("coder " x " took more than 2 dongles before compiling")
	}
	else if (msg == "is compiling") {
		if (prev1 != x " has taken a dongle" || prev2 != x " has taken a dongle")
			err("line " NR ": \"is compiling\" not immediately preceded by two \"" x " has taken a dongle\" lines")
		if (st[x] != "" && st[x] != "refactoring") err("coder " x " compiles while " st[x])
		if (ref[x] != "" && take1[x] - ref[x] < tr - 2)
			err("coder " x " refactored only " (take1[x] - ref[x]) "ms (expected " tr ")")
		nd = (n > 1) ? 2 : 1; d[1] = l; d[2] = r
		for (k = 1; k <= nd; k++) {
			dg = d[k]
			if (holder[dg] != "") err("DONGLE DUPLICATION: dongle " dg " taken by coder " x " at " t " while held by coder " holder[dg])
			if (rel[dg] != "" && take1[x] - rel[dg] < cd - 2)
				err("COOLDOWN: dongle " dg " taken by coder " x " at " take1[x] ", only " (take1[x] - rel[dg]) "ms after release (cooldown " cd ")")
			holder[dg] = x
		}
		comp[x] = t; cnt[x]++; st[x] = "compiling"; takes[x] = 0
	}
	else if (msg == "is debugging") {
		if (st[x] != "compiling") err("coder " x " debugs without compiling first")
		dt = t - comp[x]
		if (dt < tc - 2 || dt > tc + 10) err("coder " x " compiled for " dt "ms (expected " tc ")")
		holder[l] = ""; rel[l] = t
		if (n > 1) { holder[r] = ""; rel[r] = t }
		dbg[x] = t; st[x] = "debugging"
	}
	else if (msg == "is refactoring") {
		if (st[x] != "debugging") err("coder " x " refactors without debugging first")
		dt = t - dbg[x]
		if (dt < td - 2 || dt > td + 10) err("coder " x " debugged for " dt "ms (expected " td ")")
		ref[x] = t; st[x] = "refactoring"
	}
	else if (msg == "burned out") {
		burned = 1; bx = x; bt = t
		start = (comp[x] != "") ? comp[x] : 0
		delay = bt - (start + tb)
	}
	prev2 = prev1; prev1 = x " " msg
}
END {
	for (i = 1; i <= n; i++) print "COUNT " i " " (cnt[i] + 0)
	if (burned) print "BURN " bx " " bt " " delay
	if (errs > 15) print "ERR ... and " (errs - 15) " more errors"
}' "$1"
}

# run one simulation. sets: OUT (log file), RC (exit code)
run_sim() {
	OUT="$LOGDIR/run_$(echo "$*" | tr ' ' '_')_$RANDOM.log"
	timeout "$TIMEOUT" ./codexion "$@" > "$OUT" 2>"$OUT.err"
	RC=$?
}

# check one run. args: expect(burn|noburn) then the 8 program args
# prints problems, returns 0 if the run is correct
check_run() {
	local expect=$1; shift
	local n=$1 tb=$2 tc=$3 td=$4 tr=$5 req=$6 cd=$7
	run_sim "$@"
	if [ $RC -eq 124 ]; then echo "did not stop after ${TIMEOUT}s (deadlock or never ends)"; return 1; fi
	if [ $RC -ge 128 ]; then echo "CRASHED (signal $((RC-128)))"; return 1; fi
	local res; res=$(validate "$OUT" "$n" "$tb" "$tc" "$td" "$tr" "$cd")
	local bad=0
	if echo "$res" | grep -q '^ERR'; then echo "$res" | grep '^ERR' | sed 's/^ERR /log error: /'; bad=1; fi
	local burn; burn=$(echo "$res" | grep '^BURN')
	if [ "$expect" = burn ]; then
		if [ -z "$burn" ]; then echo "expected a burnout, but nobody burned out"; bad=1
		else
			local delay; delay=$(echo "$burn" | awk '{print $4}')
			if [ "$delay" -lt -2 ]; then echo "coder burned out ${delay#-}ms TOO EARLY (at $(echo "$burn" | awk '{print $3}'))"; bad=1; fi
			if [ "$delay" -gt 10 ]; then echo "burnout printed ${delay}ms after the deadline (limit 10ms)"; bad=1; fi
		fi
	else
		if [ -n "$burn" ]; then echo "coder $(echo "$burn" | awk '{print $2}') burned out at $(echo "$burn" | awk '{print $3}')"; bad=1; fi
		local low; low=$(echo "$res" | awk -v r="$req" '$1=="COUNT" && $3 < r {printf "coder %s compiled %s/%s times; ", $2, $3, r}')
		if [ -n "$low" ]; then echo "not all compiles done: $low"; bad=1; fi
	fi
	return $bad
}

# run a case RUNS times and report one OK/KO line
bench() {
	local label=$1; shift
	local expect=$1; shift
	local fails=0 i msg
	for i in $(seq 1 "$RUNS"); do
		msg=$(check_run "$expect" "$@")
		if [ $? -ne 0 ]; then
			fails=$((fails+1))
			[ $fails -eq 1 ] && FIRST_FAIL="$msg" && FIRST_LOG="$OUT"
		fi
	done
	if [ $fails -eq 0 ]; then ok "$label  ($RUNS/$RUNS runs correct)"
	elif [ $fails -lt "$RUNS" ] && [ $((fails * 4)) -le "$RUNS" ]; then
		warn "$label  ($((RUNS-fails))/$RUNS runs correct - borderline, discuss with evaluator)"
		echo "$FIRST_FAIL" | head -5 | while read -r l; do info "$l"; done
	else
		ko "$label  ($((RUNS-fails))/$RUNS runs correct)"
		echo "$FIRST_FAIL" | head -8 | while read -r l; do info "$l"; done
		info "log of a failed run: $FIRST_LOG"
	fi
}

# =============================================================================
title "PRELIMINARIES - Basics"
if [ ! -f Makefile ]; then ko "no Makefile at the root"; echo; echo "Cannot continue."; exit 1; fi
DRY=$(make -n re 2>/dev/null)
for f in -Wall -Wextra -Werror -pthread; do
	echo "$DRY" | grep -q -- "$f" && ok "Makefile uses $f" || ko "Makefile does not use $f"
done
echo "$DRY" | grep -qE '(^|[ /])cc ' && ok "Makefile compiles with cc" || warn "Makefile does not seem to use cc"
for rule in all clean fclean re; do
	grep -qE "^$rule[[:space:]]*:" Makefile && ok "rule '$rule' exists" || ko "rule '$rule' missing"
done
make fclean >/dev/null 2>&1
BUILD=$(make 2>&1); BRC=$?
if [ $BRC -ne 0 ]; then ko "make failed:"; echo "$BUILD" | grep -iE 'error|warning' | head -10 | while read -r l; do info "$l"; done; echo; echo "Cannot continue without a binary."; exit 1; fi
echo "$BUILD" | grep -qi 'warning' && ko "compilation prints warnings" || ok "compiles without warnings or errors"
[ -x ./codexion ] && ok "binary is named 'codexion'" || { ko "no binary named 'codexion'"; exit 1; }
AGAIN=$(make 2>&1)
if echo "$AGAIN" | grep -qE '(^| )(cc|gcc|clang) '; then ko "make relinks / recompiles when nothing changed"; else ok "no relink on second make"; fi
make clean >/dev/null 2>&1; ls ./*.o >/dev/null 2>&1 && ko "make clean leaves .o files" || ok "make clean removes object files"
make fclean >/dev/null 2>&1; [ -e codexion ] && ko "make fclean leaves the binary" || ok "make fclean removes the binary"
make re >/dev/null 2>&1; [ -x codexion ] && ok "make re rebuilds the binary" || { ko "make re does not rebuild"; make >/dev/null 2>&1; }
if grep -rqE 'pthread_create' --include=*.c . ; then ok "pthread_create is used (one thread per coder)"; else ko "pthread_create not found"; fi

# Norm
NORM=$(command -v norminette || ls "$HOME/.local/bin/norminette" 2>/dev/null)
if [ -n "$NORM" ]; then
	NERR=$("$NORM" $(find . -name '*.c' -o -name '*.h' | grep -v '^./.git') 2>&1 | grep -c 'Error:')
	[ "$NERR" -eq 0 ] && ok "norminette: no errors" || { ko "norminette: $NERR error(s)"; "$NORM" $(find . -name '*.c' -o -name '*.h') 2>&1 | grep -B1 'Error:' | grep -v '^--' | head -10 | while read -r l; do info "$l"; done; }
else skip "norminette not installed (install with: pip install norminette)"; fi

# Argument validation
title "PRELIMINARIES - argument handling"
TIMEOUT=5
badargs() {
	local label=$1; shift
	timeout 5 ./codexion "$@" > "$LOGDIR/badarg.log" 2>&1; local rc=$?
	if [ $rc -ge 124 ]; then ko "$label -> crashed or hung (exit $rc)"
	elif grep -qE '^[0-9]+ [0-9]+ (has taken|is compiling|is debugging|is refactoring|burned out)' "$LOGDIR/badarg.log"; then ko "$label -> simulation started instead of rejecting"
	elif [ $rc -eq 0 ]; then warn "$label -> rejected but exit code is 0 (better: non-zero)"
	else ok "$label -> rejected"; fi
}
badargs "no arguments"
badargs "7 arguments" 5 800 200 200 200 3 0
badargs "9 arguments" 5 800 200 200 200 3 0 fifo extra
badargs "negative number" 5 -800 200 200 200 3 0 fifo
badargs "non-integer (abc)" 5 800 abc 200 200 3 0 fifo
badargs "non-integer (1.5)" 5 800 200 1.5 200 3 0 fifo
badargs "integer overflow" 5 99999999999 200 200 200 3 0 fifo
badargs "empty argument" 5 "" 200 200 200 3 0 fifo
badargs "unknown scheduler (rr)" 5 800 200 200 200 3 0 rr
badargs "scheduler in capitals (FIFO)" 5 800 200 200 200 3 0 FIFO
badargs "0 coders" 0 800 200 200 200 3 0 fifo

# =============================================================================
title "GLOBAL - no global mutable variables"
make >/dev/null 2>&1
GLOB=$(nm --defined-only ./*.o 2>/dev/null | awk '$2 ~ /^[BDCGS]$/ {print $3}' | sort -u)
SLOC=$(nm --defined-only ./*.o 2>/dev/null | awk '$2 ~ /^[bdgs]$/ && $3 !~ /^\./ {print $3}' | sort -u)
[ -z "$GLOB" ] && ok "no global variables" || { ko "global variable(s) found: $(echo $GLOB)"; }
[ -n "$SLOC" ] && warn "static variable(s) found (check they are not shared state): $(echo $SLOC)"

# =============================================================================
title "README.md"
if [ ! -f "$PROJECT_DIR/README.md" ]; then ko "no README.md at the root"
else
	RM="$PROJECT_DIR/README.md"
	FIRST=$(head -1 "$RM" | tr -d '\r')
	if echo "$FIRST" | grep -qE '^(\*|_)This project has been created as part of the 42 curriculum by [a-z0-9_-]+(, [a-z0-9_-]+)*\.?(\*|_)$'; then ok "first line italic and correctly worded"
	else ko "first line wrong: \"$FIRST\""; fi
	for s in "Description" "Instructions" "Resources" "Blocking cases handled" "Thread synchronization mechanisms"; do
		grep -qiE "^#+ *$s" "$RM" && ok "section \"$s\"" || ko "section \"$s\" missing (as a heading)"
	done
	grep -qiE '\bAI\b|artificial intelligence|claude|chatgpt|copilot' "$RM" && ok "explains AI usage" || ko "no explanation of AI usage"
fi

# =============================================================================
title "CODEXION TESTING - Easy  (each case x$RUNS)"
TIMEOUT=10
bench "1 800 200 200 200 10 0 fifo   -> must burn out around 800" burn 1 800 200 200 200 10 0 fifo
TIMEOUT=60
bench "5 2000 200 200 200 10 0 fifo  -> no burnout, 10 compiles each" noburn 5 2000 200 200 200 10 0 fifo
bench "5 2000 200 200 200 7 0 edf    -> no burnout, 7 compiles each" noburn 5 2000 200 200 200 7 0 edf

title "CODEXION TESTING - Less easy  (each case x$RUNS)"
TIMEOUT=15
bench "5 500 200 200 200 10 0 fifo   -> must burn out (~500), last line, within 10ms" burn 5 500 200 200 200 10 0 fifo
TIMEOUT=60
info "(format, 2x\"has taken a dongle\" before compiling, no interleaving and no dongle"
info " duplication are checked on every run above and below)"
bench "4 410 200 100 100 5 0 edf     -> tight but feasible, no burnout" noburn 4 410 200 100 100 5 0 edf
bench "200 2000 100 100 100 2 0 edf  -> 200 coders, no burnout" noburn 200 2000 100 100 100 2 0 edf

title "CODEXION TESTING - Medium  (each case x$RUNS)"
TIMEOUT=90
bench "5 3000 200 200 200 10 400 fifo -> cooldown 400 respected, no burnout" noburn 5 3000 200 200 200 10 400 fifo
check_run noburn 5 3000 200 200 200 10 800 fifo > "$LOGDIR/f.msg"; F_RC=$?; F_OUT=$OUT
check_run noburn 5 3000 200 200 200 10 800 edf  > "$LOGDIR/e.msg"; E_RC=$?; E_OUT=$OUT
for s in fifo edf; do
	if [ $s = fifo ]; then rc=$F_RC; msgf="$LOGDIR/f.msg"; o=$F_OUT; else rc=$E_RC; msgf="$LOGDIR/e.msg"; o=$E_OUT; fi
	if [ $rc -eq 0 ]; then ok "5 3000 200 200 200 10 800 $s -> cooldown 800 respected, completes"
	elif grep -q 'burned out' "$msgf" && ! grep -qE 'log error|CRASH|did not stop' "$msgf"; then
		warn "5 3000 200 200 200 10 800 $s -> a coder burned out (sheet does not require completion here)"
	else ko "5 3000 200 200 200 10 800 $s"; head -5 "$msgf" | while read -r l; do info "$l"; done; fi
done
info "grant order (coder ids, in the order they start compiling, first 20):"
info "  fifo: $(grep 'is compiling' "$F_OUT" | head -20 | awk '{printf "%s ", $2}')"
info "  edf : $(grep 'is compiling' "$E_OUT" | head -20 | awk '{printf "%s ", $2}')"
info "(the evaluator compares these by eye: edf may serve a more urgent coder first)"

title "RECODE - FIFO to LIFO (done live during the evaluation)"
timeout 5 ./codexion 5 3000 200 200 200 1 0 lifo > "$LOGDIR/lifo.log" 2>&1
if grep -qE '^[0-9]+ [0-9]+ is compiling' "$LOGDIR/lifo.log"; then
	bench "5 3000 200 200 200 10 800 lifo -> runs correctly" noburn 5 3000 200 200 200 10 800 lifo
else
	skip "'lifo' not implemented (normal: the evaluator asks you to add it live)"
fi

# =============================================================================
title "MEMORY LEAKS, DATA RACES, DEADLOCKS"
if [ "$SKIP_SANITIZERS" = 1 ]; then skip "sanitizer checks skipped (SKIP_SANITIZERS=1)"
else
	SRCS=$(find . -name '*.c' -not -path './.git/*')
	if command -v valgrind >/dev/null 2>&1; then
		for args in "5 800 200 200 200 2 0 fifo" "1 800 200 200 200 2 0 fifo" "5 500 200 200 200 10 0 edf"; do
			valgrind --leak-check=full --show-leak-kinds=all --errors-for-leak-kinds=all --error-exitcode=42 ./codexion $args >/dev/null 2>"$LOGDIR/vg.log"
			[ $? -eq 42 ] && { ko "valgrind leaks/errors with: $args"; grep -E 'definitely|indirectly|still reachable|Invalid' "$LOGDIR/vg.log" | head -4 | while read -r l; do info "$l"; done; } || ok "valgrind: no leaks with: $args"
		done
		for tool in helgrind drd; do
			valgrind --tool=$tool ./codexion 4 800 200 200 200 2 50 edf >/dev/null 2>"$LOGDIR/$tool.log"
			E=$(grep -E 'ERROR SUMMARY' "$LOGDIR/$tool.log" | awk '{print $4}')
			[ "${E:-1}" = 0 ] && ok "valgrind --tool=$tool: 0 errors" || { ko "valgrind --tool=$tool: ${E:-?} error(s)  (see $LOGDIR/$tool.log)"; grep -E 'Possible data race|lock order|Conflicting' "$LOGDIR/$tool.log" | head -3 | while read -r l; do info "$l"; done; }
		done
	else
		info "valgrind not installed: using compiler sanitizers instead"
		if cc -Wall -Wextra -Werror -pthread -fsanitize=address -g $SRCS -o codexion_asan 2>/dev/null; then
			for args in "5 800 200 200 200 2 0 fifo" "1 800 200 200 200 2 0 fifo" "5 500 200 200 200 10 0 edf"; do
				ASAN_OPTIONS=detect_leaks=1 timeout 30 ./codexion_asan $args >/dev/null 2>"$LOGDIR/asan.log"
				grep -q 'ERROR' "$LOGDIR/asan.log" && { ko "AddressSanitizer error/leak with: $args"; grep 'ERROR\|SUMMARY' "$LOGDIR/asan.log" | head -3 | while read -r l; do info "$l"; done; } || ok "AddressSanitizer: no leaks or memory errors with: $args"
			done
		else skip "could not build with -fsanitize=address"; fi
	fi
	if cc -Wall -Wextra -Werror -pthread -fsanitize=thread -g $SRCS -o codexion_tsan 2>/dev/null; then
		TS_RUN="./codexion_tsan"
		command -v setarch >/dev/null 2>&1 && TS_RUN="setarch $(uname -m) -R ./codexion_tsan"
		for args in "5 800 200 200 200 3 0 edf" "5 800 200 200 200 3 50 fifo" "5 500 200 200 200 10 0 fifo"; do
			TSAN_OPTIONS="halt_on_error=0" timeout 60 $TS_RUN $args >/dev/null 2>"$LOGDIR/tsan.log"
			if grep -q 'FATAL: ThreadSanitizer' "$LOGDIR/tsan.log"; then skip "ThreadSanitizer cannot run on this machine (try on a 42 computer)"; break
			elif grep -q 'WARNING: ThreadSanitizer' "$LOGDIR/tsan.log"; then ko "ThreadSanitizer: data race / lock problem with: $args  (see $LOGDIR/tsan.log)"; grep -A2 'WARNING: ThreadSanitizer' "$LOGDIR/tsan.log" | head -3 | while read -r l; do info "$l"; done
			else ok "ThreadSanitizer: no data race with: $args"; fi
		done
	else skip "could not build with -fsanitize=thread"; fi
fi

# =============================================================================
title "SUMMARY"
printf "  ${G}OK: %d${Z}   ${R}KO: %d${Z}   ${Y}WARN: %d${Z}   ${B}SKIP: %d${Z}\n" $OKS $KOS $WARNS $SKIPS
if [ $KOS -eq 0 ]; then printf "\n  ${G}RESULT: OK${Z}  - every automatic check passed.\n"
else printf "\n  ${R}RESULT: KO${Z}  - fix the [KO] lines above.\n"; fi
echo "  Logs of every run are kept in: $LOGDIR"
echo "  Not checked automatically: Norm by an evaluator's eye, your explanations, and the live LIFO recode."
[ $KOS -eq 0 ] && exit 0 || exit 1
