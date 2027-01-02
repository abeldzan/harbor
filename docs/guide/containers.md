---
title: Containers
description: See, start, stop and look inside your containers in Harbor.
---
Harbor runs the real Docker Engine, so `docker`, `docker compose` and `docker buildx` do what they always did. The app shows the result, grouped by Compose project.

{% include clip.html name="up" %}

## Look inside one

Select a container to see its tabs:

- **Info**: its address, name, ports, mounts and environment.
- **Stats**: CPU, memory, network and disk as they change.
- **Logs**: searchable, with timestamps if you want them. Clearing the view keeps the logs.
- **Terminal**: a shell in the container.
- **Files**: its file system. Double-click a file to open it on your Mac, or drop files in to add them.

{% include shot.html name="logs" alt="The Logs tab showing a container's output" %}

## When there is no shell

Some images carry no shell and no tools. Turn on **Debug Shell** in the Terminal tab, or run `hb debug NAME`, and Harbor brings its own beside the container: zsh with `curl`, `vim`, `strace`, `tcpdump`, `dig` and more. It shares the container's processes and network, and shows its files at their own paths, starting in its folder with its environment. Nothing is added to the container.

Type a command it doesn't have and it offers to install it; `harbor install NAME` does the same. What you install stays, in every debug shell. The tools come from Nix: the first time takes a few minutes and about 2 GB.

## A whole project at once

Point at a project's heading to start, stop or delete all its containers. Right-click it and choose **Show Logs** to read every container's output in one window.

## Images, volumes and builds

- **Images**: pull, delete, or export one to a `.tar` file and import it elsewhere.
- **Volumes**: browse the files in one, clone it, or export it as a `.tar.gz`.
- **Builds**: each step of every build, how long it took, and where it failed.

{% include shot.html name="builds" alt="The Builds list with one build's steps and their times" %}

## See what is busy

Press <kbd>⌥⌘A</kbd> for the Activity window: every container, pod, Linux machine and [desktop]({{ '/guide/desktops/' | relative_url }}) that runs, with the CPU, memory, network and disk it uses. A desktop's row is what it takes from your Mac, not what its own system says.

The meters in **Overview** add it all up: what the Linux VM and the desktops use of your Mac together.

{% include shot.html name="activity" height=1045 alt="The Activity window listing running containers with their CPU and memory" %}

## From the keyboard

| Keys | What they do |
| --- | --- |
| <kbd>⌘1</kbd> to <kbd>⌘9</kbd> | Go to a page, in the sidebar's order |
| <kbd>⌥⌘F</kbd> | Search the list |
| <kbd>⌥⌘1</kbd> to <kbd>⌥⌘5</kbd> | Info, Stats, Logs, Terminal and Files of the container shown |
| <kbd>⌥⌘R</kbd> | Restart it |
| <kbd>⌥⌘O</kbd> | Open it in the browser |
| <kbd>⌫</kbd> | Delete what is selected, after asking |

In Logs, scrolling up pauses following so that you can read, and scrolling back to the end resumes it.
