let occurrences ~haystack ~needle =
  String.find_all ~sub:needle (fun index positions -> index :: positions) haystack []
  |> List.rev
let includes ~needle = String.includes ~affix:needle
