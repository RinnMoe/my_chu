package moe.rinn.mychu.shared

/**
 * Android target of [sharedPlatformName].
 *
 * Deliberately returns a constant: M0.1 must not depend on `Build` fields, so the
 * value stays identical between host tests and the packaged app.
 */
actual fun sharedPlatformName(): String = "Android"
