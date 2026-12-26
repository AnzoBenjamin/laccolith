type tier =
  | Nerd
  | Unicode
  | Ascii

type pack = {
  brand : string;
  prompt : string;
  verified : string;
  validated : string;
  incomplete : string;
  stale : string;
  uncertain : string;
  chevron_open : string;
  chevron_closed : string;
  rail_active : string;
  rail_settled : string;
  edit_direct : string;
  edit_worktree : string;
  tool_read : string;
  tool_search : string;
  tool_shell : string;
  cap_lock : string;
  spinner : string array;
}

let nerd =
  {
    brand = "󰣇";
    prompt = "❯";
    verified = "󰄬";
    validated = "󰦖";
    incomplete = "󰀪";
    stale = "󰅙";
    uncertain = "󰋗";
    chevron_open = "";
    chevron_closed = "";
    rail_active = "┃";
    rail_settled = "│";
    edit_direct = "󰏫";
    edit_worktree = "󰘬";
    tool_read = "󰈙";
    tool_search = "󰍉";
    tool_shell = "";
    cap_lock = "󰌾";
    spinner = [| "⠋"; "⠙"; "⠹"; "⠸"; "⠼"; "⠴"; "⠦"; "⠧"; "⠇"; "⠏" |];
  }

let unicode =
  {
    brand = "◆";
    prompt = "❯";
    verified = "✓";
    validated = "◐";
    incomplete = "!";
    stale = "✗";
    uncertain = "?";
    chevron_open = "▾";
    chevron_closed = "▸";
    rail_active = "┃";
    rail_settled = "│";
    edit_direct = "✎";
    edit_worktree = "⎇";
    tool_read = "◇";
    tool_search = "⌕";
    tool_shell = "$";
    cap_lock = "◈";
    spinner = [| "⠋"; "⠙"; "⠹"; "⠸"; "⠼"; "⠴"; "⠦"; "⠧"; "⠇"; "⠏" |];
  }

let ascii =
  {
    brand = "*";
    prompt = ">";
    verified = "[ok]";
    validated = "[~]";
    incomplete = "[!]";
    stale = "[x]";
    uncertain = "[?]";
    chevron_open = "v";
    chevron_closed = ">";
    rail_active = "|";
    rail_settled = "|";
    edit_direct = "[edit]";
    edit_worktree = "[wt]";
    tool_read = "[R]";
    tool_search = "[S]";
    tool_shell = "[$]";
    cap_lock = "[cap]";
    spinner = [| "-"; "\\"; "|"; "/" |];
  }

let of_tier = function Nerd -> nerd | Unicode -> unicode | Ascii -> ascii
