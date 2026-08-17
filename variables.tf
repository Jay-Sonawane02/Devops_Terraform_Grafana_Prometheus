variable "vpc_cidr" {
  type    = string
  default = "10.2.0.0/16"
}

variable "azs" {
  type = list(string)
  default = [
    "ap-south-1a",
    "ap-south-1b",
    "ap-south-1c",
  ]
}

variable "public_subnets" {
  type = list(string)
  default = [
    "10.2.1.0/24",
    "10.2.2.0/24",
    "10.2.3.0/24",
  ]
}

variable "private_subnets" {
  type = list(string)
  default = [
    "10.2.11.0/24",
    "10.2.12.0/24",
    "10.2.13.0/24",
  ]
}

variable "my_ip" {
  type        = string
  description = "Your IP in CIDR form for monitoring access"
  default     = "103.21.125.85/32"
}
