variable "vpc_id" {
  type = string
}

variable "public_subnets" {
  type = list(string)
}

variable "my_ip" {
  type        = string
  description = "Your IP address in CIDR form, e.g. 1.2.3.4/32"
}

variable "instance_type" {
  type    = string
  default = "t3.micro"
}
