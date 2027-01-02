# Product

<!-- impeccable:product-schema 1 -->

## Platform

macos

(A native macOS 26 app in SwiftUI with some AppKit; the skill's platform values don't include macOS. Apple's Human
Interface Guidelines for macOS are the reference.)

## Users

Developers who run containers and local Kubernetes on their own Mac, often switching from Docker Desktop or OrbStack.
They live in the terminal and `docker`/`kubectl`; the app is where they glance at what is running, open a service,
read logs, get a shell, and clean up.

## Product Purpose

Harbor runs Docker and Kubernetes on a Mac in one lightweight Linux VM, with less memory and CPU than the
alternatives, and gives that engine a native Mac app. Success: what's running, and its state, can be read at a
glance; the common actions (open, logs, shell, stop, delete) are one click away; the app feels like it belongs on
macOS.

## Positioning

A native Mac app that follows Apple's Human Interface Guidelines rather than copying another product's look, on an
engine measured against OrbStack on memory and speed.

## Operating Context

- Used alongside a terminal; containers are created by `docker run` and `docker compose`, not in the app.
- Containers are grouped by compose project. Kubernetes containers show only as pods.
- Each container gets a `*.harbor.local` domain and its own IP reachable from the Mac.
- The app hosts the daemon (`harbord`); the Linux VM may be starting or stopped.

## Capabilities and Constraints

- Tabs of equal standing, each a card in the sidebar that pictures what it runs and can be moved or turned off:
  Machines; Docker (Containers, Images, Volumes, Networks, Builds); Kubernetes (Pods, Services).
- Container detail: Info, Stats, Logs, Terminal.
- Container logos: Docker Hub's logos for official images and avatars for organisations, and GitHub owner avatars
  for ghcr.io images, fetched once and cached (this sends public image names to those sites). Images without a logo
  get a generic icon.
- macOS 26 (Liquid Glass) is the minimum.

## Brand Commitments

- Name: Harbor. App icon in `Resources/Assets.xcassets`.
- No copying of OrbStack's interface.

## Evidence on Hand

- Benchmarks against OrbStack exist only as local measurements (`build/scratch`, not in git); no published claims.

## Product Principles

1. State at a glance: running, stopped, unhealthy or failed is readable without opening anything.
2. Native first: standard macOS controls, layouts and behaviors before custom ones.
3. The terminal stays primary: the app shows and acts, and doesn't replace `docker` or `kubectl`.
4. Quiet by default: the app doesn't make the machine or the user busier than the work needs.
