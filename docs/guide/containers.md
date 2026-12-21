---
title: Containers
description: See, start, stop and look inside your containers in Harbor.
---
Harbor runs the real Docker Engine, so `docker`, `docker compose` and `docker buildx` do what they always did. The app shows the result, grouped by Compose project.

{% include clip.html name="up" label="A compose project starting in Harbor, then the web container's details, the api's logs and its CPU graph" caption="docker compose up, seen from the app." %}

## Look inside one

Select a container to see its tabs:

- **Info**: its address, name, ports, mounts and environment.
- **Stats**: CPU, memory, network and disk as they change.
- **Logs**: searchable, with timestamps if you want them. Clearing the view keeps the logs.
- **Terminal**: a shell in the container.
- **Files**: its file system. Double-click a file to open it on your Mac, or drop files in to add them.

{% include shot.html name="logs" alt="The Logs tab showing a container's output" %}

## When there is no shell

Some images carry no shell and no tools. Turn on **Debug Shell** in the Terminal tab and Harbor brings its own beside the container, with `curl`, `vim`, `strace`, `tcpdump` and more. It shares the container's processes and network, and finds its files at `/proc/1/root`. The first time takes about twenty seconds.

## A whole project at once

Point at a project's heading to start, stop or delete all its containers. Right-click it and choose **Show Logs** to read every container's output in one window.

## Images, volumes and builds

- **Images**: pull, delete, or export one to a `.tar` file and import it elsewhere.
- **Volumes**: browse the files in one, clone it, or export it as a `.tar.gz`.
- **Builds**: each step of every build, how long it took, and where it failed.

{% include shot.html name="builds" alt="The Builds list with one build's steps and their times" %}

## See what is busy

Press <kbd>⌥⌘A</kbd> for the Activity window: everything running, and what it uses.

{% include shot.html name="activity" height="784" alt="The Activity window listing running containers with their CPU and memory" %}
