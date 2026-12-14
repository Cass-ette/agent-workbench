# Offline chat rendering

All three clients bundle these MIT-licensed browser distributions. The npm tarballs were verified against the registry's SHA-512 integrity values before extraction.

| Package | Archive integrity | License |
| --- | --- | --- |
| [markdown-it 14.3.3](https://registry.npmjs.org/markdown-it/-/markdown-it-14.3.3.tgz) | `sha512-L//tDAkjTjJCU6pBUSBTgs3Kg4InVaZuUZog/b6V12UKhcDQ7S78877ibbCanRExwPuYP1CZD7Gd2dxSy1GXRg==` | [MIT](markdown-it-LICENSE) |
| [KaTeX 0.19.1](https://registry.npmjs.org/katex/-/katex-0.19.1.tgz) | `sha512-jG8uKntjSEcm2EpQOh0XturpPuuC9r3Sq5HLHdsFdWZT27E672SF19QEi+of0/YeOy15lDgRhKvr5614uRrEfA==` | [MIT](katex-LICENSE) |

- The markdown-it v14 release line provides the prebuilt browser bundle. Copy `dist/markdown-it.min.js` and omit the final source map comment.
- Copy `dist/katex.min.js`, `dist/katex.min.css` and all `dist/fonts/*.woff2` files. Remove the WOFF and TTF fallbacks from the CSS to keep every font reference local and present on disk.
- Keep both original license files alongside the distributions.
