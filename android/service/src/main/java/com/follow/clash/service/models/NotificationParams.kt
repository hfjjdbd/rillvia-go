package dev.rillvia.go.service.models

data class NotificationParams(
    val title: String = "Rillvia Go",
    val stopText: String = "STOP",
    val onlyStatisticsProxy: Boolean = false,
    val showStopAction: Boolean = true,
)
