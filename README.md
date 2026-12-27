# Wick

Wick is a tool that runs containers for MacOS. It is built on top of a custom virtual machine manager, Wisp. The goal is _wickedly_ fast execution.

<benchmark speed table>

## Install

## Published ports

`wick run -p 80:80` and Compose `ports: ["80:80"]` publish on all IPv4
interfaces, including the LAN. Open `http://localhost` on the Mac.
For Mac-only access, use `127.0.0.1:8080:80`. macOS can deny explicit
loopback binds below port 1024.

## Architecture

I wanted to explore a very fast, yet correct, container runtime on Mac

### Comparison

## Development
