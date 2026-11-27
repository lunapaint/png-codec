## Dependencies

```sh
# Install node dependencies based on package-lock.json
npm ci

# Pull submodules required for tests
git submodule update --init --recursive
```

## Compiling

```sh
npm run build
# or
npm run watch
```

## Testing

```sh
npm test
npm run lint
```

## Encoding an image

```sh
# Encode an existing png image and output a file ending with "_png-codec"
npm run encode <file>
```
