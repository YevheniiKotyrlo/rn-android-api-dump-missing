#!/usr/bin/env bash
# Shows that a react-native checkout cannot regenerate packages/react-native/ReactAndroid/api/ReactAndroid.api with
# Gradle: :packages:react-native:ReactAndroid has no apiDump task. It then runs, through api-dump.init.gradle, the
# validator's own KotlinApiBuildTask and Kotlin's abi-tools over ReactAndroid's release classes, and compares the
# abi-tools dump with the committed ReactAndroid.api.
#
# Needs: git, Node.js with Yarn 1, JDK 17, the Android SDK (ANDROID_HOME) and GNU timeout (gtimeout on macOS).
# REPRO_REF=<branch or tag> clones another ref than main; REPRO_WORK=<folder> works there in place of work/. The work
# folder's path holds no dot-folder: packages/react-native-codegen's build copies its sources untransformed below one.
#
# Exits 1 while :packages:react-native:ReactAndroid has no apiDump task, 0 once apiDump runs and leaves the committed
# ReactAndroid.api unchanged, and 2 when a step fails before that check, apiDump fails, or apiDump exists only with
# validation turned on.
set -uo pipefail

ref=${REPRO_REF:-main}
project=:packages:react-native:ReactAndroid
api_path=packages/react-native/ReactAndroid/api/ReactAndroid.api
properties_path=packages/react-native/ReactAndroid/gradle.properties
toml_path=packages/react-native/gradle/libs.versions.toml

# Ends the run as inconclusive; given a step's log, prints its last 40 lines first.
inconclusive() {
  if (($# > 1)); then
    echo "last 40 lines of $2:"
    tail -n 40 "$2"
  fi
  echo "SUMMARY: inconclusive: $1"
  exit 2
}

# The current folder as native programs read it: in Git Bash on Windows, git, java and node do not read bash's own
# spelling (/d/...), so there it comes from `pwd -W`.
native_pwd() {
  pwd -W 2> /dev/null || pwd
}

here=$(cd "$(dirname "$0")" && native_pwd) || inconclusive "cannot enter the reproducer's folder"
work=${REPRO_WORK:-$here/work}
rm -rf "$work" || inconclusive "cannot clear $work"
mkdir -p "$work" || inconclusive "cannot make $work"
work=$(cd "$work" && native_pwd) || inconclusive "cannot enter $work"
rn=$work/react-native

if command -v timeout > /dev/null 2>&1; then
  deadline=timeout
elif command -v gtimeout > /dev/null 2>&1; then
  deadline=gtimeout
else
  inconclusive "needs GNU timeout (gtimeout on macOS: brew install coreutils)"
fi

# Runs a command for at most $1 seconds: on the deadline it gets TERM, and KILL 30 seconds later.
bounded() {
  local seconds=$1
  shift
  "$deadline" -k 30 "$seconds" "$@"
}

# Names a step's failure: its deadline, or its exit status and log.
failed() {
  local step=$1 status=$2 seconds=$3 log=$4
  if ((status == 124 || status == 137)); then
    inconclusive "$step did not finish within $seconds seconds" "$log"
  fi
  inconclusive "$step exited $status" "$log"
}

host=$(uname -srm) || inconclusive "uname failed"
java_version=$(java -version 2>&1 | head -n 1) || inconclusive "java -version failed"
node_version=$(node --version) || inconclusive "node --version failed"
yarn_version=$(yarn --version) || inconclusive "yarn --version failed"
echo "host: $host; $java_version; node $node_version; yarn $yarn_version"

# 1. react-native at the ref, shallow.
bounded 1200 git clone --quiet --depth 1 --branch "$ref" https://github.com/react/react-native.git "$rn" \
  > "$work/clone.log" 2>&1 || failed "git clone" $? 1200 "$work/clone.log"
sha=$(git -C "$rn" rev-parse HEAD) || inconclusive "cannot read the cloned commit"
commit_date=$(git -C "$rn" log -1 --format=%cs) || inconclusive "cannot read the cloned commit's date"
echo "react-native $ref at $sha ($commit_date)"

# 2. What the build declares: the versions, the root build's validator, ReactAndroid's plugins and validation setting.
versions=()
for name in agp kotlin binary-compatibility-validator; do
  line=$(grep -m 1 -E "^$name = " "$rn/$toml_path") || inconclusive "no $name version in $toml_path"
  versions+=("$line")
done
validator_version=$(sed -E 's/.*"(.*)".*/\1/' <<< "${versions[2]}") || inconclusive "cannot read ${versions[2]}"
kotlin_version=$(sed -E 's/.*"(.*)".*/\1/' <<< "${versions[1]}") || inconclusive "cannot read ${versions[1]}"
echo "$toml_path: ${versions[0]}; ${versions[1]}; ${versions[2]}"
root_validator=$(grep -n -m 1 'binary.compatibility.validator' "$rn/build.gradle.kts") ||
  inconclusive "build.gradle.kts applies no binary-compatibility-validator"
root_validator_line=$(sed -E 's/^[0-9]+: *//' <<< "$root_validator") || inconclusive "cannot read $root_validator"
echo "build.gradle.kts:${root_validator%%:*}: $root_validator_line"
plugins=$(sed -n '/^plugins {/,/^}/p' "$rn/packages/react-native/ReactAndroid/build.gradle.kts" |
  grep -E '^ *(id|alias)\(' | sed -E 's/^ +//' | paste -sd ';' -) ||
  inconclusive "cannot read the plugins block of packages/react-native/ReactAndroid/build.gradle.kts"
echo "packages/react-native/ReactAndroid/build.gradle.kts plugins: ${plugins//;/; }"
disabled_line=$(grep -m 1 '^binaryCompatibilityValidator.validationDisabled=' "$rn/$properties_path") ||
  inconclusive "no binaryCompatibilityValidator.validationDisabled in $properties_path"
echo "$properties_path: $disabled_line"

# 3. The JavaScript dependencies and the codegen ReactAndroid's build runs.
(cd "$rn" && bounded 1800 yarn install --frozen-lockfile --non-interactive) > "$work/yarn-install.log" 2>&1 ||
  failed "yarn install" $? 1800 "$work/yarn-install.log"
(cd "$rn/packages/react-native-codegen" && bounded 600 yarn build) > "$work/codegen-build.log" 2>&1 ||
  failed "yarn build in packages/react-native-codegen" $? 600 "$work/codegen-build.log"
echo "yarn install and packages/react-native-codegen's yarn build: done"

# Gradle runs without a daemon, so the single-use build process it forks ends with its client at a step's deadline;
# Kotlin compiles in that process rather than in a Kotlin daemon, and the codegen built above is not built again.
gradle() {
  local seconds=$1
  shift
  (cd "$rn" && bounded "$seconds" ./gradlew --no-daemon --console=plain -Preact.internal.useHermesStable=true \
    -Pkotlin.compiler.execution.strategy=in-process -x "$project:buildCodegenCLI" "$@")
}

# Prints the line under Gradle's "What went wrong:" in a log.
went_wrong() {
  grep -m 1 -A 1 '^\* What went wrong:' "$1" | tail -n 1
}

# 4. The tasks the build registers.
gradle 1800 tasks --all > "$work/tasks.log" 2>&1 || failed "gradlew tasks --all" $? 1800 "$work/tasks.log"
api_tasks=$(grep -oE '^[^ ]*api(Build|Check|Dump)( |$)' "$work/tasks.log" | paste -sd ' ' -)
echo "./gradlew tasks --all: api tasks: ${api_tasks:-none}"

# 5. apiDump.
gradle 1800 "$project:apiDump" > "$work/apiDump.log" 2>&1
status=$?
if ((status == 0)); then
  if git -C "$rn" diff --quiet -- "$api_path"; then
    echo "SUMMARY: react-native $ref ${sha:0:10}: $project:apiDump ran and left $api_path unchanged"
    exit 0
  fi
  changed=$(git -C "$rn" diff --numstat -- "$api_path") || inconclusive "git diff failed"
  echo "SUMMARY: react-native $ref ${sha:0:10}: $project:apiDump ran and rewrote $api_path (added, removed: $changed)"
  exit 1
fi
if ((status == 124 || status == 137)); then
  failed "$project:apiDump" "$status" 1800 "$work/apiDump.log"
fi
if ! grep -q "task 'apiDump' not found" "$work/apiDump.log"; then
  reason=$(went_wrong "$work/apiDump.log")
  inconclusive "$project:apiDump failed: $reason" "$work/apiDump.log"
fi
echo "./gradlew $project:apiDump:"
went_wrong "$work/apiDump.log"

# 6. apiDump again with the validation turned on.
cp "$rn/$properties_path" "$work/gradle.properties.committed" || inconclusive "cannot copy $properties_path"
sed 's/^binaryCompatibilityValidator.validationDisabled=.*/binaryCompatibilityValidator.validationDisabled=false/' \
  "$work/gradle.properties.committed" > "$rn/$properties_path" || inconclusive "cannot rewrite $properties_path"
gradle 1800 "$project:apiDump" > "$work/apiDump-validation-on.log" 2>&1
status=$?
cp "$work/gradle.properties.committed" "$rn/$properties_path" || inconclusive "cannot restore $properties_path"
if ((status == 0)); then
  echo "SUMMARY: inconclusive: react-native $ref ${sha:0:10}: $project:apiDump runs with validationDisabled=false"
  exit 2
fi
if ((status == 124 || status == 137)); then
  failed "$project:apiDump (validationDisabled=false)" "$status" 1800 "$work/apiDump-validation-on.log"
fi
if ! grep -q "task 'apiDump' not found" "$work/apiDump-validation-on.log"; then
  reason=$(went_wrong "$work/apiDump-validation-on.log")
  inconclusive "$project:apiDump (validationDisabled=false) failed: $reason" "$work/apiDump-validation-on.log"
fi
echo "./gradlew $project:apiDump with binaryCompatibilityValidator.validationDisabled=false:"
went_wrong "$work/apiDump-validation-on.log"

# 7. The validator's own KotlinApiBuildTask over ReactAndroid's release classes.
init=(--init-script "$here/api-dump.init.gradle" "-DreproApiOutput=$work/api")
gradle 3600 "${init[@]}" "$project:reproValidatorApiBuild" > "$work/validator.log" 2>&1
status=$?
if ((status == 0)); then
  validator_lines=$(wc -l < "$work/api/validator/ReactAndroid.api") || inconclusive "no validator dump"
  validator_result="binary-compatibility-validator $validator_version's KotlinApiBuildTask wrote $((validator_lines)) lines"
  echo "$validator_result"
else
  if ((status == 124 || status == 137)); then
    failed "reproValidatorApiBuild" "$status" 3600 "$work/validator.log"
  fi
  if ! grep -q 'Incompatible version of Kotlin metadata' "$work/validator.log"; then
    reason=$(went_wrong "$work/validator.log")
    inconclusive "reproValidatorApiBuild failed: $reason" "$work/validator.log"
  fi
  supported_line=$(grep -m 1 -E 'Maximal supported Kotlin metadata version: ' "$work/validator.log") ||
    inconclusive "cannot read the supported metadata version in $work/validator.log"
  supported=$(sed -E 's/.*version: ([0-9.]*[0-9]).*/\1/' <<< "$supported_line") || inconclusive "cannot read $supported_line"
  class_line=$(grep -m 1 -E '/[^ ]+ Kotlin metadata version: ' "$work/validator.log") ||
    inconclusive "cannot read the class's metadata version in $work/validator.log"
  metadata=$(sed -E 's/.*version: ([0-9.]*[0-9]).*/\1/' <<< "$class_line") || inconclusive "cannot read $class_line"
  validator_result="binary-compatibility-validator $validator_version's KotlinApiBuildTask reads Kotlin metadata up to"
  validator_result+=" $supported and stops on ReactAndroid's $metadata"
  echo "binary-compatibility-validator $validator_version's KotlinApiBuildTask over ReactAndroid's release classes:"
  went_wrong "$work/validator.log"
  grep -m 1 -A 3 'Incompatible version of Kotlin metadata' "$work/validator.log"
fi

# 8. abi-tools at the catalog's Kotlin version, against the committed ReactAndroid.api.
gradle 1800 "${init[@]}" "$project:reproAbiToolsDump" > "$work/abi-tools.log" 2>&1 ||
  failed "reproAbiToolsDump" $? 1800 "$work/abi-tools.log"
abi_line=$(grep -m 1 '^abi-tools ' "$work/abi-tools.log") || inconclusive "reproAbiToolsDump printed no abi-tools line"
echo "${abi_line%% dumped to *}"
committed=$rn/$api_path
dump=$work/api/abi-tools/ReactAndroid.api
[[ -s $dump ]] || inconclusive "reproAbiToolsDump wrote no $dump"
diff --strip-trailing-cr "$committed" "$dump" > "$work/abi-tools.diff"
only_committed=$(grep -c '^<' "$work/abi-tools.diff")
only_dump=$(grep -c '^>' "$work/abi-tools.diff")
committed_lines=$(wc -l < "$committed") || inconclusive "cannot read $committed"
dump_lines=$(wc -l < "$dump") || inconclusive "cannot read $dump"
default_impls_committed=$(grep -c '^public .*[$]DefaultImpls ' "$committed")
default_impls_dump=$(grep -c '^public .*[$]DefaultImpls ' "$dump")
marker_committed=$(grep -c 'DefaultConstructorMarker;)V' "$committed")
marker_dump=$(grep -c 'DefaultConstructorMarker;)V' "$dump")
echo "$api_path: $((committed_lines)) lines; abi-tools $kotlin_version dump: $((dump_lines)) lines"
echo "lines only in the committed file: $only_committed; lines only in the abi-tools dump: $only_dump"
echo "\$DefaultImpls classes: committed $default_impls_committed, abi-tools $default_impls_dump"
echo "constructors taking DefaultConstructorMarker: committed $marker_committed, abi-tools $marker_dump"
echo "diff $api_path <abi-tools dump>:"
cat "$work/abi-tools.diff"

echo "SUMMARY: react-native $ref ${sha:0:10}: $project has no apiDump task (validationDisabled true or false);" \
  "$validator_result; abi-tools $kotlin_version's dump differs from the committed ReactAndroid.api by" \
  "$only_committed lines only in the committed file and $only_dump only in the dump"
exit 1
