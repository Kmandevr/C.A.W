// Android build of the app; the C++ engine is compiled into libcaw.so through CMake (engine/CMakeLists.txt).
plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The AutoStacc Hub's signing-certificate SHA-256 (docs/companion-protocol.md): -PhubCertSha256=<64 hex digits, or 32
// colon-separated pairs>, which CI takes from the repository variable HUB_CERT_SHA256. Normalised to uppercase hex
// without colons; empty (the default) means the app accepts no companion. A malformed value fails the build.
val hubCertSha256: String = run {
    val raw = (findProperty("hubCertSha256") as String?)?.trim().orEmpty()
    val format = Regex("[0-9A-Fa-f]{64}|[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){31}")
    if (raw.isNotEmpty() && !format.matches(raw)) {
        throw GradleException("hubCertSha256 must be a SHA-256 digest: 64 hex digits or 32 colon-separated pairs")
    }
    raw.replace(":", "").uppercase()
}

android {
    namespace = "com.kmandevr.caw"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Permanent once released: updates only install over an app with the same id and signing key.
        applicationId = "com.kmandevr.caw"
        // Android 8.0: every device has AAudio.
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // The pinned companion signer (above); CompanionClient.kt accepts no companion while it is empty.
        buildConfigField("String", "HUB_CERT_SHA256", "\"$hubCertSha256\"")
        // 64-bit ARM: the phones C.A.W targets. Every ABI listed builds the engine again.
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
        externalNativeBuild {
            cmake {
                // Only arm64 for the engine too: Flutter's plugin adds the other ABIs back to ndk.abiFilters,
                // which built and packed libcaw.so for them (unused on the phones C.A.W targets).
                abiFilters += listOf("arm64-v8a")
                arguments += listOf("-DCAW_TOOLS=OFF", "-DANDROID_STL=c++_static")
                // CI sets CAW_CCACHE so unchanged engine sources aren't compiled again.
                if (System.getenv("CAW_CCACHE") == "1") {
                    arguments += listOf("-DCMAKE_C_COMPILER_LAUNCHER=ccache", "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache")
                }
            }
        }
    }

    // Two builds of one app (owner, 2026-11-17: "the GitHub build has everything; the Play build follows Play's
    // rules"), with the same applicationId and key, so either installs over the other. github is today's APK; play
    // drops the install permissions (src/play/AndroidManifest.xml) and the app hides its self-updater
    // (lib/platform/distribution.dart), since Google Play does the updating. Build with --flavor github or play.
    flavorDimensions += "store"
    productFlavors {
        create("github") {
            dimension = "store"
            buildConfigField("boolean", "SELF_UPDATES", "true")
        }
        create("play") {
            dimension = "store"
            // MainActivity answers caw/updates with notImplemented: no PackageInstaller code is reachable.
            buildConfigField("boolean", "SELF_UPDATES", "false")
        }
    }
    buildFeatures {
        buildConfig = true
    }

    externalNativeBuild {
        cmake {
            path = file("../../../engine/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    // Native libraries are stored compressed, so the APK download is much smaller (the on-device compiler alone
    // is about 78 MB uncompressed); Android unpacks them once at install. Decision in docs/decisions.md.
    packaging {
        jniLibs {
            // Also what lets Isolated run: the isolated host (libcaw_plugin_host.so, below) is an executable, and
            // Android lets an app targeting API 29+ execute only files installed to nativeLibraryDir; only extracted
            // (legacy) packaging puts them there. Without it the engine reports the host missing beside the engine.
            useLegacyPackaging = true
            // cloudflared is an executable named like a library (the AI tunnel); it is built stripped, and must
            // reach the device byte for byte.
            keepDebugSymbols += "**/libcloudflared.so"
        }
    }

    // The isolated plug-in host (engine/CMakeLists.txt, CAW_ISOLATED_HOST): an executable the engine starts for
    // Isolated components and plug-ins, packed as lib/<abi>/libcaw_plugin_host.so because only lib*.so files are
    // extracted into the native library folder, the one place an app may exec from (docs/decisions.md, 2026-12-10).
    // The engine's CMake build copies it into this folder per build type; the jniLibs merge waits for that build.
    val pluginHostJniLibs = layout.buildDirectory.dir("caw-plugin-host").get().asFile
    buildTypes.configureEach {
        val dir = File(pluginHostJniLibs, name)
        externalNativeBuild { cmake { arguments += "-DCAW_ANDROID_JNILIBS=${dir.invariantSeparatorsPath}" } }
        sourceSets.maybeCreate(name).jniLibs.srcDir(dir)
    }

    // The on-device C++ compiler, when CI packaged it (engine/compiler/package-android.sh): the library and its
    // offline data. Without it the app works and says the compiler isn't in this build.
    val compilerPackage = System.getenv("CAW_COMPILER_PACKAGE")
    if (compilerPackage != null) {
        sourceSets.getByName("main") {
            jniLibs.srcDir("$compilerPackage/jniLibs")
            assets.srcDir("$compilerPackage/assets")
        }
    }

    // cloudflared for the AI connector's public tunnel, when CI built it (app/android/cloudflared/build.sh):
    // jniLibs/arm64-v8a/libcloudflared.so. Without it the app works and says the tunnel isn't in this build.
    val tunnelPackage = System.getenv("CAW_TUNNEL_PACKAGE")
    if (tunnelPackage != null) {
        sourceSets.getByName("main") {
            jniLibs.srcDir("$tunnelPackage/jniLibs")
        }
    }

    // CI signs every build with one fixed key from repository secrets, so each APK installs over the last.
    // Without those secrets (a local build) the standard debug key is used.
    val keystorePath = System.getenv("CAW_KEYSTORE_PATH")
    signingConfigs {
        if (keystorePath != null) {
            create("caw") {
                storeFile = file(keystorePath)
                storePassword = System.getenv("CAW_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("CAW_KEY_ALIAS")
                keyPassword = System.getenv("CAW_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("caw") ?: signingConfigs.getByName("debug")
        }
        debug {
            signingConfig = signingConfigs.findByName("caw") ?: signingConfigs.getByName("debug")
        }
    }
}

// A variant's jniLibs merge runs after its engine build, which writes libcaw_plugin_host.so (above) into its folders.
tasks.configureEach {
    val variant = Regex("merge(\\w+)JniLibFolders").matchEntire(name)?.groupValues?.get(1) ?: return@configureEach
    dependsOn(tasks.matching { it.name == "externalNativeBuild$variant" })
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
