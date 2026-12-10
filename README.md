# eshell-ghostel-takeover

Run terminal programs from eshell in a
[ghostel](https://github.com/dakra/ghostel) terminal, without a list of
visual commands. Replaces `eat-eshell-mode`.

Commands run as normal eshell processes. When a program asks for a real
terminal, a ghostel buffer takes over the eshell window:

- **Full-screen programs** (vim, htop, less, fzf) hand back to eshell as
  soon as they leave the alternate screen.
- **Cursor-control programs** (REPLs, progress bars) hand back on exit,
  and their final screen is copied into eshell.

Prefix a command with `tui` to force it into ghostel from the start
(`tui ssh host`). Killing the takeover buffer sends SIGHUP.

## Setup (elpaca + use-package)

```elisp
(use-package eshell-ghostel-takeover
  :ensure (:host github :repo "jam1015/eshell-ghostel-takeover")
  :after ghostel
  :demand t
  :config (eshell-ghostel-takeover-mode 1))
```

With [send-to-term](https://github.com/jam1015/send-to-term), redirect
sends to the takeover buffer:

```elisp
(add-hook 'send-to-term-redirect-functions #'eshell-ghostel-takeover-buffer)
```

Note: uses ghostel's internal `ghostel--redraw-now`, so ghostel updates
may need a matching change here.
