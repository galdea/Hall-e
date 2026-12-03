// ML Kit’s file speech recognizer ships Kotlin 2.4 class files.
buildscript {
    repositories { google(); mavenCentral() }
    dependencies {
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:2.4.0")
        classpath("com.android.tools:r8:9.1.57")
    }
}

plugins {
    id("com.android.application") version "9.0.0" apply false
}
