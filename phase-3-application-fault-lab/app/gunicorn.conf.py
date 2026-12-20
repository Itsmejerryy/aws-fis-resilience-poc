bind = "0.0.0.0:8080"
workers = 2
threads = 4
preload_app = False
timeout = 150


def post_worker_init(worker):
    from app import start_control
    start_control()
