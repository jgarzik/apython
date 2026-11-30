from io import BytesIO, StringIO
from token import ENDMARKER
from tokenize import _generate_tokens_from_c_tokenizer, generate_tokens, tokenize


sources = (
    "value = f'{{head}} {word=!r:>{width}} tail'\n",
    'value = f"{f"{value}"} {(mapping["key"])}"\n',
    "value = rf'{{raw}} \\N{value}'\n",
    "value = f'\\" + "N{SPACE}{value:}'\n",
    "value = f'''🔗\nstart {value  # comment\n} end\né'''\n",
    "value = f'{value:3\n}'\n",
    "value = f'{value:{{}}}'\n",
    "value = f'{value:=4}'\n",
    "value = f'}'\n",
)

for source in sources:
    for tokens in (
        lambda: _generate_tokens_from_c_tokenizer(StringIO(source).readline),
        lambda: generate_tokens(StringIO(source).readline),
        lambda: tokenize(BytesIO(source.encode()).readline),
    ):
        try:
            print([(t.type, t.string, t.start, t.end, t.line)
                   for t in tokens() if t.type != ENDMARKER])
        except Exception as error:
            print(type(error).__name__, error.args)
