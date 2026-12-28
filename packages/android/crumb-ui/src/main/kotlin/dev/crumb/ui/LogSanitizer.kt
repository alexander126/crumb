package dev.crumb.ui

import dev.crumb.core.CrumbFailureText

internal object LogSanitizer {
    private val controlCharacters = Regex("[\\u0000-\\u001F\\u007F]")

    fun sanitize(value: String): String = CrumbFailureText.redact(value).replace(controlCharacters, " ")
}
