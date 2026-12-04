# ADR 0003: Android background delivery with a keep-alive foreground service

Status: accepted for Experiment 1 (2026-12-04). Must be validated on the user's tablet.

## Context

A new screenshot should reach the tablet, and raise a notification, while the app is in the background and
the screen may be off. A local notification can only be posted by a running, connected app. Android caches
backgrounded apps and freezes their processes shortly afterwards (and Doze suspends network access), which
kills a plain WebSocket. The options for real-time delivery are:

1. **Push (FCM).** Doze-friendly and needs no service on the tablet (the `firebase_messaging` plugin needs no
   hand-written Kotlin), but the desktop needs Firebase credentials and Google's servers. The spec says not to
   add infrastructure until it is shown necessary.
2. **A foreground service.** The only way to keep a socket open without push. Shows a persistent notification.
   It can be written in Kotlin or wrapped by a plugin such as `flutter_foreground_task`.
3. **WorkManager polling.** At best every 15 minutes, and the spec forbids polling.

## Decision

Use a minimal Kotlin foreground service (type `connectedDevice`) that does no networking. It only keeps the
process alive, so the app's single Dart sync client keeps its WebSocket and asks the native side to post a
local notification when a `doc_added` arrives and the UI is not visible. Tapping it opens that document.
Kotlin is what the spec names for Android background services; it also avoids a plugin dependency.

An earlier draft used a second, Kotlin-only "watch" client in the service. That was dropped: it meant two
protocol implementations and two connections for no benefit.

## If it is not reliable

In order: request the battery-optimization exemption (`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`); then a push
wake-up (FCM or a self-hosted UnifiedPush/ntfy server on the desktop) that only tells the app to reconnect.
