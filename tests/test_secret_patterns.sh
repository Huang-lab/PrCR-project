#!/usr/bin/env bash
# Regression test for the secret, path, cloud-identifier, and notebook-output
# detectors in scripts/check_hygiene.sh and scripts/scan_history.sh.
#
# All identifier probes are assembled from synthetic fragments at runtime so no
# literal cloud or workspace token exists in source text.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PASS=0
FAIL=0

ok()  { printf '\033[32mok\033[0m   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '\033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }
expect_cond() {
    if eval "$2"; then ok "$1"; else bad "$1"; fi
}

# Load PATTERNS from scan_history.sh
eval "$(sed -n '/^PATTERNS=(/,/^)/p' "$ROOT/scripts/scan_history.sh")"
[ "${#PATTERNS[@]}" -gt 0 ] || { echo "could not read PATTERNS from scan_history.sh" >&2; exit 1; }

DESCS=(); SAMPLES=(); EXPECT=()
want()   { DESCS+=("$1"); SAMPLES+=("$2"); EXPECT+=(yes); }
unwant() { DESCS+=("$1"); SAMPLES+=("$2"); EXPECT+=(no); }

want   "password, colon and a space"  '    password: "hunter2",'
want   "password, colon no space"     '    password:"hunter2",'
want   "password, equals and spaces"  '  password = "hunter2"'
want   "single-quoted value"          "  password = 'hunter2'"
want   "PASSWORD in a .env line"      'DB_PASSWORD=hunter2'
want   "api key, snake case"          '  api_key: "livekey-abcdefghijklmnop"'
want   "api key, kebab case"          '  api-key: "abcdefghijklmnop"'
want   "secret"                       '  secret: "abcdefghijklmnop"'
want   "access token"                 '  access_token = "abcdefghijklmnop"'
want   "credentials in a URL"         'DATABASE_URL=postgres://appuser:hunter2@localhost:5432/app'
want   "AWS access key"               'AKIAIOSFODNN7EXAMPLE'
want   "GitHub PAT"                   'ghp_abcdefghijklmnopqrstuvwxyz0123'
want   "PEM private key header"       '-----BEGIN OPENSSH PRIVATE KEY-----'
want   "Minerva project path"         'ref=/sc/arion/projects/lab/ref.fa'
want   "macOS home path"              "path = '/Users/someone/data'"

unwant "empty value in a .example"    'password='
unwant "quoted empty value"           'password: ""'
unwant "env indirection"              'PASSWORD=${DB_PASSWORD}'
unwant "command substitution"         'PASSWORD=$(vault read db/password)'
unwant "read from the environment"    '  password: process.env.password,'
unwant "a plain URL"                  'url = "https://ftp.ensembl.org/pub/release-115/"'
unwant "a bare word"                  'passwords are stored hashed'

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- 1. scan_history.sh PATTERNS via git grep -E -----------------------------
echo "== 1. scan_history.sh PATTERNS via git grep -E (${#PATTERNS[@]} patterns) =="
mkdir -p "$TMP/pat" && cd "$TMP/pat"
git init -q .
: > samples.txt
for s in "${SAMPLES[@]}"; do printf '%s\n' "$s" >> samples.txt; done
git add samples.txt >/dev/null
git -c user.email=t@example.invalid -c user.name=t commit -qm samples

MATCHED=" "
for p in "${PATTERNS[@]}"; do
    lines=$(git grep -nIE "$p" HEAD -- samples.txt 2>/dev/null | cut -d: -f3 | tr '\n' ' ' || true)
    MATCHED="$MATCHED$lines "
done

i=0
while [ "$i" -lt "${#SAMPLES[@]}" ]; do
    n=$((i+1))
    hit=no
    case "$MATCHED" in *" $n "*) hit=yes ;; esac
    if [ "$hit" = "${EXPECT[$i]}" ]; then
        if [ "$hit" = yes ]; then ok "detected: ${DESCS[$i]}"; else ok "ignored:  ${DESCS[$i]}"; fi
    elif [ "${EXPECT[$i]}" = yes ]; then
        bad "MISSED: ${DESCS[$i]}  <<${SAMPLES[$i]}>>"
    else
        bad "false positive: ${DESCS[$i]}  <<${SAMPLES[$i]}>>"
    fi
    i=$((i+1))
done

# --- 2. Parity between check_hygiene.sh and scan_history.sh ------------------
echo
echo "== 2. Detector parity and .scanignore registration =="
HYG_ID_RE=$(grep -E '^ID_RE=' "$ROOT/scripts/check_hygiene.sh" || true)
SCAN_ID_RE=$(grep -E '^ID_RE=' "$ROOT/scripts/scan_history.sh" || true)
expect_cond "ID_RE defined and identical in both scripts" '[ -n "$HYG_ID_RE" ] && [ "$HYG_ID_RE" = "$SCAN_ID_RE" ]'

HYG_NB_FN=$(sed -n '/^nb_output_names_patient_id()/,/^}/p' "$ROOT/scripts/check_hygiene.sh")
SCAN_NB_FN=$(sed -n '/^nb_output_names_patient_id()/,/^}/p' "$ROOT/scripts/scan_history.sh")
expect_cond "nb_output_names_patient_id defined and identical in both scripts" '[ -n "$HYG_NB_FN" ] && [ "$HYG_NB_FN" = "$SCAN_NB_FN" ]'

expect_cond "tests/test_secret_patterns.sh listed in .scanignore" 'grep -qFx "tests/test_secret_patterns.sh" "$ROOT/.scanignore"'

# --- 3. check_hygiene.sh end-to-end ------------------------------------------
echo
echo "== 3. check_hygiene.sh end-to-end =="
mkdir -p "$TMP/hyg/scripts" && cd "$TMP/hyg"
git init -q .
cp "$ROOT/scripts/check_hygiene.sh" "$ROOT/scripts/scan_history.sh" scripts/
printf 'x\n' > .gitignore

run_hygiene() { OUT="$(bash scripts/check_hygiene.sh 2>&1)"; }

# 3a. Hardcoded password check
cat > knexfile.js <<'JS'
export default {
  connection: {
    database: "app",
    user: "app-user",
    password: "hunter2",
  },
};
JS
git add -A >/dev/null
if run_hygiene; then
    bad "passed a file with a hardcoded password"
else
    if printf '%s' "$OUT" | grep -q 'hunter2'; then
        bad "echoed the secret value into its own output"
    else
        ok "hardcoded password rejected, value withheld from the report"
    fi
    if printf '%s' "$OUT" | grep -q 'knexfile.js:5'; then
        ok "reported the offending file and line"
    else
        bad "did not report knexfile.js:5"
    fi
fi

cat > knexfile.js <<'JS'
export default {
  connection: {
    database: process.env.database,
    user: process.env.username,
    password: process.env.password,
  },
};
JS
cat > .env.example <<'ENV'
username=app-user
password=
database=app
ENV
git add -A >/dev/null
if run_hygiene; then
    ok "env-var config plus .env.example passes"
else
    bad "rejected a clean env-var config"
fi

# 3b. Machine-local and cluster path rules in check_hygiene.sh
check_path_rejected() {
    local label="$1" content="$2"
    printf '%s\n' "$content" > p.py
    git add p.py >/dev/null
    if run_hygiene; then
        bad "hygiene missed path: $label"
    else
        ok "hygiene rejected path: $label"
    fi
    git rm -qf p.py >/dev/null
}

check_path_rejected "Minerva /sc/arion/" 'RAW = "/sc/arion/projects/synthetic/outs"'
check_path_rejected "Minerva /hpc/users/" 'RAW = "/hpc/users/synthetic/visium"'
check_path_rejected "Linux dotted /home/first.last/" 'RAW = "/home/first.last/visium"'
check_path_rejected "Linux uppercase /home/Upper/" 'RAW = "/home/UpperUser/visium"'
check_path_rejected "Windows single-backslash C:\\Users\\" 'RAW = r"C:\Users\synthetic\OneDrive"'
check_path_rejected "macOS /Users/" 'RAW = "/Users/synthetic/visium"'

printf 'URL = "https://example.org/Users_guide"\nREL = "results/visium/table.csv"\n' > clean_paths.py
git add clean_paths.py >/dev/null
if run_hygiene; then ok "clean relative path and URL accepted"; else bad "rejected clean relative path or URL"; fi
git rm -qf clean_paths.py >/dev/null

# 3c. Assembled synthetic Controlled-Tier / cloud bucket markers in check_hygiene.sh
WB2="wb""-synthetic-marker-""0000"
WB3="wb""-syn-mark-two-""0000"
WB_UP="WB""-SYNTHETIC-MARKER-""0000"
NS_OK="aou""-rw-""c0ffee00"
NS_UP="AOU""-RW-""C0FFEE00"
FC_SEC="fc""-secure-00000000-0000-0000-0000-""000000000000"
FC_PLAIN="fc""-00000000-0000-0000-0000-""000000000000"
GS_URI="gs""://synthetic-clinical-bucket"

check_id_hygiene() {
    local label="$1" token="$2" secret_sub="$3"
    printf 'CFG = "%s"\n' "$token" > id_probe.py
    git add id_probe.py >/dev/null
    if run_hygiene; then
        bad "hygiene missed identifier: $label"
    else
        if printf '%s' "$OUT" | grep -qi "$secret_sub"; then
            bad "hygiene echoed identifier value for $label"
        elif printf '%s' "$OUT" | grep -q 'id_probe.py:1'; then
            ok "hygiene rejected $label with value withheld"
        else
            bad "hygiene failed on $label without reporting id_probe.py:1"
        fi
    fi
    git rm -qf id_probe.py >/dev/null
}

check_id_hygiene "2-word wb project" "$WB2" "synthetic-marker"
check_id_hygiene "3-word wb project" "$WB3" "syn-mark-two"
check_id_hygiene "uppercase WB project" "$WB_UP" "SYNTHETIC-MARKER"
check_id_hygiene "aou-rw namespace" "$NS_OK" "c0ffee00"
check_id_hygiene "uppercase AOU-RW namespace" "$NS_UP" "C0FFEE00"
check_id_hygiene "fc-secure bucket" "$FC_SEC" "000000000000"
check_id_hygiene "fc- plain bucket" "$FC_PLAIN" "000000000000"
check_id_hygiene "gs:// bucket URI" "$GS_URI" "synthetic-clinical-bucket"

# .hygieneignore exemption for ID_RE
printf 'CFG = "%s"\n' "$WB2" > exempt_id.md
printf 'exempt_id.md\n' > .hygieneignore
git add exempt_id.md .hygieneignore >/dev/null
if run_hygiene; then ok "hygiene honours .hygieneignore for ID_RE"; else bad "hygiene ignored .hygieneignore for ID_RE"; fi
git rm -qf exempt_id.md .hygieneignore >/dev/null

# Negative ID_RE checks (must NOT fire)
BENIGN_PH="wb""-xxxx-xxxx"
BENIGN_5D="wb""-api-port-12345"
BENIGN_1W="wb""-oneword-1234"
BENIGN_FC="fc""-secure-your-bucket-id"
cat > benign_ids.md <<EOF
placeholder_wb = "$BENIGN_PH"
five_digits = "$BENIGN_5D"
one_word = "$BENIGN_1W"
left_attached_wb = "x$WB2"
nine_hex_ns = "${NS_OK}1"
left_attached_ns = "x$NS_OK"
placeholder_fc = "$BENIGN_FC"
not_gs = "notgs://synthetic-bucket"
EOF
git add benign_ids.md >/dev/null
if run_hygiene; then ok "benign identifier lookalikes and placeholders pass hygiene"; else bad "false positive on benign identifier lookalikes: $OUT"; fi
git rm -qf benign_ids.md >/dev/null

# 3d. Stored notebook output checks in check_hygiene.sh
write_nb() {
    local path="$1" src_text="$2" out_text="$3"
    cat > "$path" <<EOF
{
 "cells": [
  {
   "cell_type": "code",
   "execution_count": 1,
   "metadata": {
    "tags": [
     "qc"
    ]
   },
   "outputs": [
    {
     "data": {
      "text/plain": [
       "summary_ok"
      ]
     },
     "output_type": "execute_result"
    }
   ],
   "source": [
    "$src_text"
   ]
  },
  {
   "cell_type": "code",
   "execution_count": 2,
   "metadata": {},
   "outputs": [
    {
     "name": "stdout",
     "output_type": "stream",
     "text": [
      "$out_text"
     ]
    }
   ],
   "source": [
    "print(1)"
   ]
  }
 ],
 "nbformat": 4,
 "nbformat_minor": 5
}
EOF
}

for col in "person_id" "patient_id" "participant_id" "MRN"; do
    write_nb bad_out.ipynb "x = 1" "$col  recurrence"
    git add bad_out.ipynb >/dev/null
    if run_hygiene; then
        bad "hygiene passed notebook output containing $col"
    else
        ok "hygiene failed notebook output containing $col"
    fi
    git rm -qf bad_out.ipynb >/dev/null
done

# Minified single-line notebook fallback
printf '{"cells":[{"cell_type":"code","outputs":[{"output_type":"stream","text":["patient_id\\n"]}],"source":["x=1"]}],"nbformat":4,"nbformat_minor":5}\n' > mini.ipynb
git add mini.ipynb >/dev/null
if run_hygiene; then bad "hygiene passed minified notebook with patient_id output"; else ok "hygiene failed minified notebook with patient_id output"; fi
git rm -qf mini.ipynb >/dev/null

# Source-only patient_id/person_id with generic output must warn, NOT fail
write_nb src_only.ipynb "df[['person_id', 'patient_id', 'mrn']]" "imperson_idx subpatient_idx auc=0.81"
git add src_only.ipynb >/dev/null
if run_hygiene; then
    if printf '%s' "$OUT" | grep -q 'WARN:'; then
        ok "notebook naming patient_id only in source cell warns and exits 0"
    else
        bad "notebook with generic output did not emit WARN"
    fi
else
    bad "hygiene falsely failed notebook naming patient_id only in source cell: $OUT"
fi

# .hygieneignore exemption for notebook output
write_nb exempt_nb.ipynb "x = 1" "patient_id  1"
printf 'exempt_nb.ipynb\n' > .hygieneignore
git add exempt_nb.ipynb .hygieneignore >/dev/null
if run_hygiene; then ok "hygiene honours .hygieneignore for notebook output"; else bad "hygiene ignored .hygieneignore for notebook output"; fi
git rm -qf src_only.ipynb exempt_nb.ipynb .hygieneignore >/dev/null

# --- 4. scan_history.sh tree, --full history, .scanignore, and exit status ---
echo
echo "== 4. scan_history.sh tree, --full history, .scanignore, and exit status =="
mkdir -p "$TMP/hist/scripts" && cd "$TMP/hist"
git init -q .
cp "$ROOT/scripts/check_hygiene.sh" "$ROOT/scripts/scan_history.sh" scripts/
printf 'CONVENTIONS.md\nignored_nb.ipynb\nignored_id.py\n' > .scanignore
printf 'Example doc key: AKIAIOSFODNN7EXAMPLE\n' > CONVENTIONS.md
printf 'CFG = "%s"\n' "$WB2" > ignored_id.py
write_nb ignored_nb.ipynb "x = 1" "patient_id  1"
write_nb clean_src.ipynb "SELECT person_id, patient_id FROM cohort" "n_patients = 40"
git add -A >/dev/null
git -c user.email=t@example.invalid -c user.name=t commit -qm "clean base with scanignored files"

# Extract only the body under a specific "== <prefix>" section header so section 1
# (deleted files) and section 5 (largest blobs) cannot make filename checks vacuous.
scan_section() {
    local text="$1" heading="$2"
    printf '%s\n' "$text" | awk -v h="== $heading" '
        index($0, h) > 0 { inside = 1; next }
        inside && index($0, "== ") > 0 { inside = 0 }
        inside { print }
    '
}

SCAN_OUT="$(bash scripts/scan_history.sh --full 2>&1)"
SCAN_RC=$?
SCAN_S3="$(scan_section "$SCAN_OUT" "3. Sensitive patterns")"
SCAN_S4="$(scan_section "$SCAN_OUT" "4. Sensitive patterns")"
expect_cond "scan_history.sh --full exits 0 and omits .scanignore / source-only files" '[ "$SCAN_RC" -eq 0 ] && ! printf "%s\n%s" "$SCAN_S3" "$SCAN_S4" | grep -qE "(CONVENTIONS\.md|ignored_id\.py|ignored_nb\.ipynb|clean_src\.ipynb)"'

# Tree-only ID_RE and notebook detection + non-zero exit
printf 'BUCKET = "%s"\n' "$GS_URI" > leak_id.py
write_nb leak_nb.ipynb "x = 1" "patient_id  001"
git add leak_id.py leak_nb.ipynb >/dev/null
git -c user.email=t@example.invalid -c user.name=t commit -qm "add leaks"

TREE_OUT="$(bash scripts/scan_history.sh 2>&1)"
TREE_RC=$?
TREE_S3="$(scan_section "$TREE_OUT" "3. Sensitive patterns")"
expect_cond "tree-only scan_history.sh exits 1 on findings" '[ "$TREE_RC" -ne 0 ]'
expect_cond "tree-only scan_history.sh reports leak_id.py:1 without value in section 3" 'printf "%s" "$TREE_S3" | grep -q "leak_id.py:1" && ! printf "%s" "$TREE_OUT" | grep -q "synthetic-clinical-bucket"'
expect_cond "tree-only scan_history.sh reports leak_nb.ipynb in section 3" 'printf "%s" "$TREE_S3" | grep -q "leak_nb.ipynb"'

# Delete both leaks from HEAD and verify --full history still catches both and exits 1
git rm -qf leak_id.py leak_nb.ipynb >/dev/null
git -c user.email=t@example.invalid -c user.name=t commit -qm "remove leaks from working tree"

TREE_CLEAN_OUT="$(bash scripts/scan_history.sh 2>&1)"
TREE_CLEAN_RC=$?
expect_cond "tree-only scan_history.sh exits 0 once working tree is clean" '[ "$TREE_CLEAN_RC" -eq 0 ]'

FULL_OUT="$(bash scripts/scan_history.sh --full 2>&1)"
FULL_RC=$?
FULL_S4="$(scan_section "$FULL_OUT" "4. Sensitive patterns")"
expect_cond "scan_history.sh --full exits 1 on historical leaks deleted from HEAD" '[ "$FULL_RC" -ne 0 ]'
expect_cond "scan_history.sh --full reports historical leak_id.py:1 without value in section 4" 'printf "%s" "$FULL_S4" | grep -q "leak_id.py:1" && ! printf "%s" "$FULL_OUT" | grep -q "synthetic-clinical-bucket"'
expect_cond "scan_history.sh --full reports historical leak_nb.ipynb in section 4" 'printf "%s" "$FULL_S4" | grep -q "leak_nb.ipynb"'

echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
