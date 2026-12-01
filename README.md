# ReactAndroid's `apiDump` task is missing on react-native `main`

`packages/react-native/ReactAndroid/api/ReactAndroid.api` is the committed snapshot of ReactAndroid's public API. On
`main`, `./gradlew :packages:react-native:ReactAndroid:apiDump` fails with "task 'apiDump' not found", so the snapshot
cannot be regenerated with Gradle.

`./reproduce.sh` clones react-native's `main` (depth 1) into `work/` and:

1. prints the AGP, Kotlin and binary-compatibility-validator versions of `packages/react-native/gradle/libs.versions.toml`,
   the root `build.gradle.kts` line that applies the validator, the `plugins` block of
   `packages/react-native/ReactAndroid/build.gradle.kts` and its `binaryCompatibilityValidator.validationDisabled`;
2. runs `yarn install` and `yarn build` in `packages/react-native-codegen`;
3. lists the `apiBuild`, `apiCheck` and `apiDump` tasks `./gradlew tasks --all` names;
4. runs `./gradlew :packages:react-native:ReactAndroid:apiDump`, then again with
   `binaryCompatibilityValidator.validationDisabled=false`;
5. through `api-dump.init.gradle`, runs over ReactAndroid's release classes the validator's own
   `kotlinx.validation.KotlinApiBuildTask`, and `org.jetbrains.kotlin:abi-tools` at the catalog's Kotlin version under
   the root build's `apiValidation` settings, and compares the abi-tools dump with the committed `ReactAndroid.api`.

Every Gradle call passes `-Preact.internal.useHermesStable=true`, `-x :packages:react-native:ReactAndroid:buildCodegenCLI`
(the codegen is built in step 2), `--no-daemon` and `-Pkotlin.compiler.execution.strategy=in-process`.

It needs git, Node.js with Yarn 1, JDK 17, the Android SDK (`ANDROID_HOME`) and GNU `timeout` (`gtimeout` on macOS).
It exits 1 while ReactAndroid has no `apiDump` task, 0 once `apiDump` runs and leaves the committed `ReactAndroid.api`
unchanged, and 2 when a step fails before that check. `REPRO_REF=<branch or tag>` clones another ref than `main`.
Run it from a folder whose path holds no dot-folder: below one, `packages/react-native-codegen`'s build copies its Flow
sources into `lib/` untransformed, and ReactAndroid's codegen task fails on them.

The `ReproducerApp/` folder is the template's and is not used.
