# Image for the audio-check service: Python for the script, ffprobe to read audio track titles.
FROM python:3-alpine
RUN apk add --no-cache ffmpeg
