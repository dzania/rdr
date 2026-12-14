# rdr


Small PDF reader inside the terminal utilizing Kitty graphics protocol if you know zathura then you should feel at home.
## Installation

rdr runs on macOS. It needs a terminal that supports the kitty graphics protocol, such as kitty or Ghostty.

### Nix

Run it without installing:

```sh
nix run github:dzania/rdr -- paper.pdf
```

Install it into your profile (on older Nix the subcommand is `nix profile install`):

```sh
nix profile add github:dzania/rdr
```

Or add it to a nix-darwin flake:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin.url = "github:nix-darwin/nix-darwin";
    rdr.url = "github:dzania/rdr";
    rdr.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { nix-darwin, rdr, ... }: {
    darwinConfigurations.my-mac = nix-darwin.lib.darwinSystem {
      modules = [
        ({ pkgs, ... }: {
          environment.systemPackages = [
            rdr.packages.${pkgs.stdenv.hostPlatform.system}.default
          ];
        })
      ];
    };
  };
}
```

With Home Manager, put the same package in `home.packages`.

To build from a checkout:

```sh
nix build
./result/bin/rdr paper.pdf
```

### From source

You need Zig 0.17 and MuPDF from Homebrew. SQLite comes with macOS.

```sh
brew install mupdf
zig build --release=safe
./zig-out/bin/rdr paper.pdf
```

## Usage

```sh
rdr <file> [page]
```

`page` is 1-based.

rdr opens PDF, EPUB, XPS, CBZ, and Markdown (`.md`, `.markdown`). Markdown follows GitHub's dialect, with tables, task lists, and strikethrough, and is laid out on A4 pages. Relative image paths resolve from the file's directory.

## Live reload

rdr watches the file it shows and reloads it when it changes, keeping the page, the position on it, and the zoom. Edit LaTeX or Markdown in one pane and read the result in another.

A PDF reloads as soon as its writer adds the closing `%%EOF`, so a LaTeX or Typst build shows up before the compiler exits. A file swapped in by a rename, as some editors save, is followed too. While a file is half-written, or broken, rdr keeps showing the last version that opened and says why in the status line.

On an M-series Mac, a recompiled 30-page LaTeX paper is on screen about 7 ms after pdflatex writes its last byte. Markdown is laid out in full on every save, so the time grows with the file: about 20 ms for a 20 KB README and about 80 ms for 120 KB.

`R` reloads by hand.

## Keybindings

### Document

| Key | Action |
| --- | --- |
| `j` / `k` | Scroll down / up |
| `h` / `l` | Scroll left / right |
| `d` / `u` | Half a screen down / up |
| `J` / `Space` | Next page |
| `K` / `b` | Previous page |
| `gg` / `G` | First / last page |
| `+` / `-` | Zoom in / out |
| `=` | Fit width |
| `R` | Reload the file |
| `Tab` | Open the index |
| `:` | Open the command line |
| `Esc` | Clear the selection |
| `q` / `Ctrl-c` | Quit |

Pages are stacked as in zathura's continuous mode, so scrolling runs from one page into the next, and `j`, `k`, `d`, `u`, and the wheel glide instead of jumping. The page number in the status line is the page in the middle of the screen, and `J` and `K` move from it.

The mouse wheel scrolls. Drag to select text; when you release, rdr copies it to the clipboard through OSC 52, which kitty allows by default and which also works over SSH.

### Index

| Key | Action |
| --- | --- |
| `j` / `k` | Move down / up |
| `l` | Expand the entry |
| `h` | Collapse the entry, or move to its parent |
| `L` / `H` | Expand / collapse all |
| `gg` / `G` | First / last entry |
| `Enter` / `Space` | Jump to the entry |
| `Tab` / `Esc` | Close the index |
| `q` / `Ctrl-c` | Quit |

### Command line

`:` opens a command line on the status row, as in zathura.

| Command | Action |
| --- | --- |
| `:bmark <name>` | Bookmark the top of the screen, or move an existing bookmark there |
| `:bjump <name>` | Jump to a bookmark |
| `:bdelete <name>` | Delete a bookmark |
| `:blist` | List the bookmarks |
| `:<number>` | Go to a page |
| `:q` / `:quit` | Quit |

| Key | Action |
| --- | --- |
| `Enter` | Run the command |
| `Tab` | Complete a command or bookmark name |
| `Backspace` | Delete a character; on an empty line, close it |
| `Ctrl-w` / `Ctrl-u` | Delete a word / the whole line |
| `Esc` / `Ctrl-c` | Close without running |

### Bookmark list

| Key | Action |
| --- | --- |
| `j` / `k` | Move down / up |
| `gg` / `G` | First / last bookmark |
| `Enter` / `Space` | Jump to the bookmark |
| `Esc` | Close the list |
| `q` / `Ctrl-c` | Quit |

## Bookmarks

A bookmark has a name, a page, and a position down that page in points, so it lands on the same line at any zoom.

rdr identifies a document by a BLAKE3 hash of its bytes, not by its path. Bookmarks stay with a file you rename, move, or copy. The last path each document was opened from is kept as well: when a file changes in place, say a LaTeX paper you recompile, rdr sees new bytes at a known path and treats them as a new revision of the same document. A file that is both edited and moved starts without bookmarks.

The hash is computed the first time you use a bookmark command, so opening a file costs nothing extra. Bookmarks live in a SQLite database at `$XDG_DATA_HOME/rdr/rdr.sqlite3`, or `~/.local/share/rdr/rdr.sqlite3` when `XDG_DATA_HOME` is unset. Several rdr windows can use it at once; each command reads the latest rows first.

## Resume

In a terminal with the [Program Resume Protocol](https://www.superlogical.com/rex/docs/build/program-resume) (OSC 7577), such as Rex, rdr comes back after the terminal restarts. Each time scrolling settles on a new page, rdr tells the terminal the command that reopens the document there: `rdr <absolute path> <page>`, with the page at the top of the screen. Zoom and the position within the page are not kept yet.

Quitting with `q` or `:q` withdraws the command, so a document you closed stays closed. A signal or a lost terminal leaves it in place.

rdr sends nothing unless the terminal sets `OSC7577_TOKEN`. Rex asks before it runs a command no trust rule names, so add a rule for `rdr` to its config if you want documents back without a prompt.

## Roadmap

These are the steps toward zathura parity. Checked items work today.

- [x] Vim-style scrolling and page navigation
- [x] Zoom and fit to width
- [x] Index (table of contents)
- [x] Mouse text selection with copy to clipboard
- [x] Live reload, and Markdown
- [ ] Search: `/`, `?`, `n`, `N`
- [ ] Count prefixes: `10G`, `5j`
- [ ] Follow links (`f`) and show link targets (`F`)
- [ ] Jump list: `Ctrl-o`, `Ctrl-i`
- [ ] Marks: `m{a-z}` to set, `'{a-z}` to jump
- [ ] Best-fit zoom (`a`) and zathura's fit width key (`s`)
- [ ] Rotation (`r`)
- [ ] Recolor for dark mode (`Ctrl-r`)
- [ ] Dual-page view
- [ ] Reload on file change, automatic and with `R`
- [ ] Remember the last page of each file
- [x] Reopen at the same page after a terminal restart (OSC 7577)
- [x] Bookmarks that survive renames and in-place edits
- [x] Command line (`:`) with completion
- [ ] `:open` and `:info`
- [ ] Config file with remappable keys
- [ ] Password-protected PDFs
- [ ] Presentation mode
- [ ] Test and document the other formats MuPDF opens (EPUB, XPS, CBZ)
- [ ] SyncTeX
- [ ] Linux support (input wait currently uses kqueue)
