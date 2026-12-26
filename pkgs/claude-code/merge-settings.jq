# Layer the caller's settings (stdin) over the profile ($profile[0]) the way
# Claude Code layers settings sources: objects merge key by key, arrays are
# joined without duplicates, and any other value comes from the caller.
def layer($low; $high):
  if ($low | type) == "object" and ($high | type) == "object" then
    reduce ($high | keys_unsorted[]) as $k ($low;
      .[$k] = if has($k) then layer(.[$k]; $high[$k]) else $high[$k] end)
  elif ($low | type) == "array" and ($high | type) == "array" then
    reduce ($low + $high)[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end)
  else $high end;

if type == "object" then layer($profile[0]; .)
else error("settings must be a JSON object") end
