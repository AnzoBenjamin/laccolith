type mode =
  | Obsidian
  | Chalk
  | Native
  | No_color

type palette = {
  reset : string;
  bold : string;
  dim : string;
  accent : string;
  muted : string;
  ok : string;
  warn : string;
  err : string;
  uncertain : string;
  border : string;
  border_focus : string;
  hover_bg : string;
  diff_add : string;
  diff_del : string;
}

let obsidian =
  {
    reset = "\x1b[0m";
    bold = "\x1b[1m";
    dim = "\x1b[2m";
    accent = "\x1b[38;2;125;211;252m";
    muted = "\x1b[38;2;148;163;184m";
    ok = "\x1b[38;2;52;211;153m";
    warn = "\x1b[38;2;251;191;36m";
    err = "\x1b[38;2;251;113;133m";
    uncertain = "\x1b[38;2;192;132;252m";
    border = "\x1b[38;2;71;85;105m";
    border_focus = "\x1b[38;2;56;189;248m";
    hover_bg = "\x1b[48;2;30;41;59m";
    diff_add = "\x1b[38;2;52;211;153m";
    diff_del = "\x1b[38;2;251;113;133m";
  }

let chalk =
  {
    reset = "\x1b[0m";
    bold = "\x1b[1m";
    dim = "\x1b[2m";
    accent = "\x1b[38;2;2;132;199m";
    muted = "\x1b[38;2;100;116;139m";
    ok = "\x1b[38;2;5;150;105m";
    warn = "\x1b[38;2;217;119;6m";
    err = "\x1b[38;2;225;29;72m";
    uncertain = "\x1b[38;2;147;51;234m";
    border = "\x1b[38;2;203;213;225m";
    border_focus = "\x1b[38;2;2;132;199m";
    hover_bg = "\x1b[48;2;241;245;249m";
    diff_add = "\x1b[38;2;5;150;105m";
    diff_del = "\x1b[38;2;225;29;72m";
  }

let native =
  {
    reset = "\x1b[0m";
    bold = "\x1b[1m";
    dim = "\x1b[2m";
    accent = "\x1b[36m";
    muted = "\x1b[90m";
    ok = "\x1b[32m";
    warn = "\x1b[33m";
    err = "\x1b[31m";
    uncertain = "\x1b[35m";
    border = "\x1b[90m";
    border_focus = "\x1b[36m";
    hover_bg = "\x1b[7m";
    diff_add = "\x1b[32m";
    diff_del = "\x1b[31m";
  }

let no_color =
  {
    reset = "";
    bold = "";
    dim = "";
    accent = "";
    muted = "";
    ok = "";
    warn = "";
    err = "";
    uncertain = "";
    border = "";
    border_focus = "";
    hover_bg = "";
    diff_add = "";
    diff_del = "";
  }

let of_mode = function
  | Obsidian -> obsidian
  | Chalk -> chalk
  | Native -> native
  | No_color -> no_color
