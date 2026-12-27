"""
gunicorn.conf.py — worker settings shared by every way of deploying this app.

gunicorn loads this file by itself from the folder it starts in (/app in both
container images).  Flags on the command line override it, so:

- Dockerfile / docker-compose.yml: the CMD sets the same values explicitly.
- Jetstream2_Dashboard_Deploy: its start command sets only the bind address,
  worker class, threads and timeout.  Everything below comes from here.

Keep these in step with the Dockerfile's CMD.
"""

# Two processes for the server's two cores; threads (8) come from the command line.
workers = 2

# Import the app once, before forking, so the workers share numpy/xarray/dask/
# matplotlib (~200-400MB) instead of each loading a copy.
preload_app = True

# Replace each worker after ~300 requests, as a guard against slow memory growth.
max_requests = 300
max_requests_jitter = 30
