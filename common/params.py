from openpilot.common.params_pyx import Params, ParamKeyType, UnknownKeyName, put_nonblocking, \
                                        put_bool_nonblocking # pylint: disable=no-name-in-module, import-error
assert Params
assert ParamKeyType
assert UnknownKeyName
assert put_nonblocking
assert put_bool_nonblocking


def dp_num(params, key, default, typ=int):
  """Parse a numeric param WITHOUT ever crashing the caller.

  EON(BRUNCH): Params.get raises UnknownKeyName when the compiled params_pyx.so
  doesn't know the key, and returns None for an empty/missing value (this device
  has a documented history of empty param files after resets/sync races).
  Bare int(params.get(k)) therefore crash-looped controlsd/LateralPlanner at
  init time -> UI stuck on "waiting for controls to start" forever.
  Any failure returns `default` instead.
  """
  try:
    v = params.get(key, encoding="utf-8")
  except Exception:
    return default
  if v is None or v == "":
    return default
  try:
    return typ(v)
  except (ValueError, TypeError):
    return default


def dp_int(params, key, default=0):
  return dp_num(params, key, default, int)


def dp_float(params, key, default=0.0):
  return dp_num(params, key, default, float)

if __name__ == "__main__":
  import sys

  params = Params()
  key = sys.argv[1]
  assert params.check_key(key), f"unknown param: {key}"

  if len(sys.argv) == 3:
    val = sys.argv[2]
    print(f"SET: {key} = {val}")
    params.put(key, val)
  elif len(sys.argv) == 2:
    print(f"GET: {key} = {params.get(key)}")
