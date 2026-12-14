import ast, operator as op

OPS = {ast.Add: op.add, ast.Sub: op.sub, ast.Mult: op.mul, ast.Div: op.truediv,
       ast.Mod: op.mod, ast.FloorDiv: op.floordiv, ast.Pow: op.pow,
       ast.USub: op.neg, ast.UAdd: op.pos}

def ev(n):
    if isinstance(n, ast.Constant) and type(n.value) in (int, float):
        return n.value
    if isinstance(n, ast.UnaryOp):
        return OPS[type(n.op)](ev(n.operand))
    if isinstance(n, ast.BinOp):
        a, b = ev(n.left), ev(n.right)
        if isinstance(n.op, ast.Pow) and (abs(a) > 1e6 or abs(b) > 100):
            raise ValueError("too large")
        return OPS[type(n.op)](a, b)
    raise ValueError("unsupported")

def handle(query, results):
    expr = query.replace("^", "**").strip().rstrip("=")
    if len(expr) > 100 or not any(c in expr for c in "+-*/%"):
        return None
    try:
        return {"title": "Calculator", "text": f"{query} = {ev(ast.parse(expr, mode='eval').body)}"}
    except Exception:
        return None
