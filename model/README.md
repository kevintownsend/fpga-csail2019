# Reference Model (`model/`)

Golden reference models and test vector generators for 3072-bit modular squaring ($W(i+1) = W(i)^2 \bmod n$).

## Planned Contents

- Arbitrary-precision software reference implementation matching the hardware representation (e.g., redundant/Montgomery/limb conversion)
- Test vector generation for unit-level arithmetic blocks and multi-iteration solver checkpoints
- Cross-checking scripts comparing RTL simulation outputs against golden values
