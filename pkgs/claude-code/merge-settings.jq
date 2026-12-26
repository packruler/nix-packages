# Layer the caller's settings (stdin) over the profile ($profile[0]) into one
# object, following Claude Code's rules for two settings sources: objects merge
# key by key, lists are joined without duplicates, and any other value comes
# from the caller. `fallbackModel` and `modelPicker` are ordered, so Claude Code
# never merges them and the caller's value replaces the profile's.
#
# A `Read(/x)` or `Edit(/x)` permission rule is relative to the directory of the
# file it is in. The merged file lives elsewhere, so those rules are rewritten
# to absolute ones (`//dir/x`) with $profileDir and $callerDir.
def layer($low; $high):
  if ($low | type) == "object" and ($high | type) == "object" then
    reduce ($high | keys_unsorted[]) as $k ($low;
      .[$k] = if has($k) then layer(.[$k]; $high[$k]) else $high[$k] end)
  elif ($low | type) == "array" and ($high | type) == "array" then
    reduce ($low + $high)[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end)
  else $high end;

def anchor($dir):
  if (.permissions? | type) == "object" then
    .permissions |= with_entries(
      if (.key | IN("allow", "deny", "ask")) and (.value | type) == "array" then
        .value |= map(
          if type == "string" and test("^(Read|Edit)\\(/[^/]") then
            sub("\\(/"; "(/" + ($dir | rtrimstr("/")) + "/")
          else . end)
      else . end)
  else . end;

if length != 1 or (.[0] | type) != "object" then
  error("settings must be one JSON object")
else
  .[0] as $caller
  | layer($profile[0] | anchor($profileDir); $caller | anchor($callerDir))
  | reduce ("fallbackModel", "modelPicker") as $k (.;
      if $caller | has($k) then .[$k] = $caller[$k] else . end)
end
