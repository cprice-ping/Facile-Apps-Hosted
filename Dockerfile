# Use official Node.js LTS (later) image
FROM node:lts-alpine

# Patch OS packages (zlib, openssl, ...) to latest available fixes
RUN apk upgrade --no-cache

# Pull musl fix from Alpine 3.25 (not yet in the 3.24 repo)
RUN apk add --no-cache --upgrade musl musl-utils \
    --repository=https://dl-cdn.alpinelinux.org/alpine/v3.25/main

# Create and set working directory
WORKDIR /usr/src/app

# Install app dependencies
# Copy package.json and package-lock.json (if available)
COPY package*.json ./
RUN npm ci --omit=dev

# Remove npm from the runtime image: the app runs `node server.js` directly,
# and npm's bundled packages (undici, glob, minimatch, ...) carry CVEs of
# their own. Rebuild the image instead of installing packages in-place.
RUN rm -rf /usr/local/lib/node_modules/npm /usr/local/bin/npm /usr/local/bin/npx

# Copy application source
COPY . .

# Default environment variable for port
ENV PORT=3000

# Expose application port
EXPOSE ${PORT}

# Start the application
CMD ["node", "server.js"]
