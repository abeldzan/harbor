---
title: Run a cluster
description: Turn on Harbor's Kubernetes and use it with the images you build.
---
Harbor can run Kubernetes in the same VM as your containers. Turn it on in **Settings → Kubernetes**. The first time, it downloads k3s, about 70 MB.

When the switch settles, your kubeconfig has a `harbor` context. If you already had a context selected, it stays selected, so your commands don't move to another cluster by surprise. If you had none, `harbor` is selected.

Select it before you follow this page, here or in Harbor's menu bar menu, under **Kubernetes Context**. Harbor doesn't include `kubectl` itself, so install it if you don't have it:

```sh
brew install kubectl
kubectl config use-context harbor
kubectl get nodes
```

{% include clip.html name="kube" label="Harbor's Pods and Services lists: a redis pod's details, then the web service and the three pods behind it" %}

## Use the image you just built

The cluster uses the same Docker, so there is nothing to push, load or tag for a registry:

```sh
docker build -t my-app:dev .
kubectl create deployment my-app --image=my-app:dev
kubectl expose deployment my-app --port=80
```

Give the image a tag other than `latest`. Kubernetes always tries to pull `latest` from a registry.

## Reach a service

Each service has a name on your Mac:

```sh
curl http://my-app.default.svc.harbor.local
```

Pod and service IP addresses work too, and `LoadBalancer` services also answer on `localhost`. A headless service's name leads to its pods.

## Stop it, or start over

- Turning the switch off stops the cluster and keeps everything you deployed.
- **Reset Cluster** deletes everything deployed and starts a fresh one. Your images stay.

The version is k3s v1.31.4, with one node.
