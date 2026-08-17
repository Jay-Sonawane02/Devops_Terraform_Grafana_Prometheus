terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "ap-south-1"
}

module "network" {
  source = "./modules/network"

  vpc_cidr        = var.vpc_cidr
  azs             = var.azs
  public_subnets  = var.public_subnets
  private_subnets = var.private_subnets
}

module "app" {
  source = "./modules/app"

  vpc_id           = module.network.vpc_id
  public_subnets   = module.network.public_subnets
  private_subnets  = module.network.private_subnets
  monitoring_sg_id = module.monitoring.monitoring_sg_id
}

module "monitoring" {
  source = "./modules/monitoring"

  vpc_id         = module.network.vpc_id
  public_subnets = module.network.public_subnets
  my_ip          = var.my_ip
}
