# Multi-stage build for React frontend

# Build stage
FROM node:20-alpine AS builder

WORKDIR /app

# Copy package files
COPY package.json ./

# Install dependencies
RUN npm install

# Copy source code
COPY . .

# Build the application
RUN npm run build

# Production stage
FROM nginx:alpine

# Copy custom nginx config
COPY nginx.conf /etc/nginx/conf.d/default.conf

# Runs before nginx (stock image entrypoint): drops the HTTP->HTTPS redirect when
# FORCE_HTTPS=false. sed strips a CR in case the file was checked out with CRLF.
COPY docker-entrypoint-https.sh /docker-entrypoint.d/40-force-https.sh
RUN sed -i 's/\r$//' /docker-entrypoint.d/40-force-https.sh && chmod +x /docker-entrypoint.d/40-force-https.sh

# Copy built assets from builder
COPY --from=builder /app/dist /usr/share/nginx/html

# Expose port 80
EXPOSE 80

# Start nginx
CMD ["nginx", "-g", "daemon off;"]
