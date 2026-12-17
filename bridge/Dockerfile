FROM python:3.12-slim
RUN pip install --no-cache-dir 'requests>=2.32.4,<3'
COPY server.py /app/server.py
WORKDIR /config
ENV PYTHONDONTWRITEBYTECODE=1
USER 1000:1000
ENTRYPOINT ["python", "/app/server.py"]
