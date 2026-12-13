FROM node:22-alpine
CMD ["node", "-e", "require('node:http').createServer((req, res) => res.end(req.url === '/health' ? 'ok' : `${process.env.RAILWAY_SERVICE_NAME} placeholder`)).listen(process.env.PORT || 8080)"]
